// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Captured context targets keep a menu action independent of the foreground pane.
enum SplitTabMenuCommand {
    case create([UUID], Session2Split.Layout)
    case layout(UUID, Session2Split.Layout)
    case add(UUID, UUID)
    case remove(UUID, UUID)
    case swap(UUID, UUID, UUID)
    case unsplit(UUID)
}

/// One browser window: a sidebar and the selected tab's page card. No native tab group.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSUserInterfaceValidations, NSMenuItemValidation, LibraryHost {
    struct SpaceTabRow: Equatable {
        let id: UUID
        var title: String
        let isPinned: Bool
        let isSelected: Bool
        let isLoaded: Bool
    }

    private(set) var windowID: UUID?
    private(set) var spaceKey: SpaceKey?
    /// False while the window is showing a display session that is not a catalog tab.
    private(set) var showsCatalogTab: Bool
    private(set) var spaceTabRows: [SpaceTabRow] = []

    var onClose: ((BrowserWindowController) -> Void)?
    var onBecameKey: ((BrowserWindowController) -> Void)?
    var onNewTab: ((BrowserWindowController) -> Void)?
    /// Return false to keep the window open. Nil allows the close.
    var onShouldClose: ((BrowserWindowController) -> Bool)?
    /// Nil allows sidebar actions. The workspace sets this false while commands are suspended.
    var canInteract: (() -> Bool)?
    var onFrameChange: (() -> Void)?
    /// When set, Return goes here instead of straight to the bound session.
    /// The workspace uses it to promote an empty space's display session into a tab.
    var onSubmitAddress: (() -> Void)?
    /// Builds the command bar's rows from the catalog. Nil ranks the typed address alone.
    var commandBarProvider: ((BrowserWindowController, String, [CommandBarLocation], [CommandBarLocation]) -> CommandBarInput)?
    /// The sessions (spaces) this window's palettes list, each with its tabs.
    var paletteSessionsProvider: ((BrowserWindowController) -> [PaletteSession])?
    /// ⌘P's Now Playing rows and their Play or Pause (mac-now-playing D2).
    var paletteNowPlayingProvider: ((BrowserWindowController) -> [PaletteNowPlaying])?
    var paletteMediaToggle: ((UUID) -> Void)?
    /// Runs a chosen row. Nil navigates an address row on the bound session.
    var commandBarPerformer: ((BrowserWindowController, CommandBarRow, Bool) -> Void)?
    /// Favorites, history, and Reading List for the start page and the bar. Nil skips them.
    var commandLibrary: BrowserLibraryController?

    private let passwordPresentation = PasswordPagePresentation()

    func refreshPasswordIndicator(controller: PasswordPageController) {
        guard session.runtime?.passwordPage === controller else { return }
        browserToolbar.addressView.bindPasswordPrompt(controller)
    }

    func presentPasswordPrompt(_ model: PasswordPageController.Prompt?, controller: PasswordPageController) {
        guard session.runtime?.passwordPage === controller else { return }
        refreshPasswordIndicator(controller: controller)
        // The tab's icon heads the prompt only for the tab's own site, not a login in another
        // site's frame (`mac-controls` D6i).
        let icon = session.committedURL.flatMap { url in
            model.flatMap { LoginOrigin(url: url) == $0.candidate.login.origin ? sidebar.cachedFavicon(for: url) : nil }
        }
        passwordPresentation.showPrompt(model, controller: controller, anchor: addressAnchor, icon: icon)
    }
    func presentPasswordSuggestions(controller: PasswordPageController) {
        guard session.runtime?.passwordPage === controller, let webView = session.webView else { return }
        passwordPresentation.showSuggestions(controller: controller, webView: webView)
    }
    func presentPasswordSaved() {
        passwordPresentation.saved(anchor: addressAnchor)
    }
    @objc func autofillPasswords(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        session.runtime?.passwordPage?.showForFocusedField()
    }

    @objc func showPasswordPrompt(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        session.runtime?.passwordPage?.reopenSavePrompt()
    }
    @objc func savePasswordPrompt(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        let controller = session.runtime?.passwordPage
        Task { await controller?.savePrompt() }
    }
    @objc func copyPromptPassword(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        session.runtime?.passwordPage?.copyPassword()
    }
    @objc func neverSavePassword(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        session.runtime?.passwordPage?.neverForSite()
    }
    @objc func dismissPasswordPrompt(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        session.runtime?.passwordPage?.notNow()
    }
    @objc func useStrongPassword(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        let controller = session.runtime?.passwordPage
        Task { await controller?.useStrongPassword() }
    }

    private var sealingForWorkspaceTeardown = false
    private var boundSession: BrowserSession
    private let sidebar = SidebarViewController()
    private let reservation = SidebarReservationController()
    private(set) var foldHost: SidebarFoldHost!
    private(set) var compactInput: CompactModeInput!
    private var appearanceObserver: NSObjectProtocol?
    private var reduceMotionObserver: NSObjectProtocol?
    private var windowButtonObservers: [NSObjectProtocol] = []
    private var positioningNativeButtons = false
    private var titlebarPlacementScheduled = false
    private var fullScreenTransition = false
    private var sidebarTitlebarAccessory: NSTitlebarAccessoryViewController?
    var appKitOwnsWindowButtons: Bool {
        fullScreenTransition || window?.styleMask.contains(.fullScreen) == true
    }

    /// Standard buttons never leave their native titlebar parent. Only their
    /// position changes in a normal window; AppKit owns full screen. Frames are
    /// always the resting spot for the current state: a fold sets them at its
    /// start and moves each button's own layer there on the fold's spring.
    /// They ride the sidebar column (`mac-card-chrome` D3): in its top band while it
    /// shows (docked or peeking); off screen with it once hidden, and `isHidden`
    /// when the fold has settled, so nothing is drawn over the page's corner.
    func positionTitlebarControls() {
        guard !positioningNativeButtons, let window, let root = window.contentView,
              sidebarTitlebarAccessory != nil else { return }
        positioningNativeButtons = true
        defer { positioningNativeButtons = false }
        let shown = compactInput == nil || compactMode.state != .hidden
        // The column's resting frame (a travelling fold moves its model frame); hidden,
        // the lights rest one column width further out, where the fold carries them.
        let column = sidebar.columnSurface.convert(sidebar.columnSurface.bounds, to: root)
            .offsetBy(dx: -(foldHost?.sidebarTravel ?? 0), dy: 0)
        let away: CGFloat = shown ? 0 : (sidebarTrailing ? column.width : -column.width)
        let hidden = !appKitOwnsWindowButtons && !shown && foldHost?.isFolding != true
        for (index, type) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let button = window.standardWindowButton(type) else { continue }
            if button.appearance != nil { button.appearance = nil }
            if button.isHidden != hidden { button.isHidden = hidden }
            if !appKitOwnsWindowButtons, let parent = button.superview {
                let x = column.minX + away + ChromeTokens.Arc.bandLightsCenterX[index]
                let centre = parent.convert(NSPoint(x: x,
                    y: root.bounds.maxY - ChromeTokens.Arc.bandLightsCenterY), from: root)
                let size = ChromeTokens.Arc.lightsSize
                let frame = NSRect(x: centre.x - size / 2, y: centre.y - size / 2, width: size, height: size)
                if button.frame != frame { button.frame = frame }
            }
        }
    }

    /// Lights hidden at the end of a Hide come back, still off screen, before a Show
    /// or peek measures its followers, so the fold carries them in with the column.
    private func revealWindowButtonsForFold() {
        guard let window, !appKitOwnsWindowButtons else { return }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type), button.isHidden { button.isHidden = false }
        }
    }

    /// Everything outside the sidebar and page whose window position a fold changes:
    /// only the traffic lights, which ride the column (`mac-card-chrome` D8).
    private func foldFollowers() -> [NSView] {
        guard !appKitOwnsWindowButtons, let window else { return [] }
        return [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
            .compactMap { window.standardWindowButton($0) }
    }

    /// AppKit can finish positioning a standard button after sending its frame
    /// notification. Coalesce repairs after that layout pass, rather than inside it.
    func scheduleTitlebarControlPlacement() {
        guard !closed, !titlebarPlacementScheduled else { return }
        titlebarPlacementScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.titlebarPlacementScheduled = false
            guard !self.closed else { return }
            self.positionTitlebarControls()
        }
    }

    private func installWindowButtonTracking() {
        guard let window else { return }
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .top
        let rowHeight = ChromeTokens.Arc.controlsRow
        let host = TitlebarControlsView(frame: NSRect(x: 0, y: 0, width: window.frame.width, height: rowHeight))
        host.setAccessibilityIdentifier("titlebar.sidebar")
        host.onLayout = { [weak self] in self?.scheduleTitlebarControlPlacement() }
        host.onAppearanceChange = { [weak self] in self?.scheduleTitlebarControlPlacement() }
        // The page card reaches up under the titlebar: its top takes clicks, hover and scrolls.
        host.forwardsClicks = { [weak self] view in
            guard let self else { return false }
            return view.isDescendant(of: self.pageSurface)
        }
        accessory.view = host
        sidebarTitlebarAccessory = accessory
        window.addTitlebarAccessoryViewController(accessory)
        let repair: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed, !self.positioningNativeButtons,
                      !self.fullScreenTransition else { return }
                self.scheduleTitlebarControlPlacement()
            }
        }
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = window.standardWindowButton(type) else { continue }
            button.postsFrameChangedNotifications = true
            windowButtonObservers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: button, queue: .main, using: repair))
        }
        // AppKit can move the native titlebar parent without changing a button's
        // local frame. Repair after those moves too, keeping the window-space y fixed.
        var trackedHosts: Set<ObjectIdentifier> = []
        for anchor in [window.contentView, window.standardWindowButton(.closeButton)?.superview,
                       accessory.view.superview].compactMap({ $0 }) {
            var ancestor: NSView? = anchor
            while let host = ancestor, trackedHosts.insert(ObjectIdentifier(host)).inserted {
                host.postsFrameChangedNotifications = true
                host.postsBoundsChangedNotifications = true
                for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
                    windowButtonObservers.append(NotificationCenter.default.addObserver(
                        forName: name, object: host, queue: .main, using: repair))
                }
                ancestor = host.superview
            }
        }
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification,
                     NSWindow.didResignMainNotification, NSWindow.didChangeOcclusionStateNotification] {
            windowButtonObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: window, queue: .main, using: repair))
        }
    }

    private func returnWindowButtonsToAppKit() {
        fullScreenTransition = true
        // No reparenting or cached frames: AppKit already owns all three controls.
        positionTitlebarControls()
    }

    private func restoreWindowButtonsAfterFullScreen() {
        fullScreenTransition = false
        applyChromeGeometry()
        window?.contentView?.layoutSubtreeIfNeeded()
        browserToolbar?.positionWindowButtons()
        scheduleTitlebarControlPlacement()
    }
    var compactMode: CompactModeController { compactInput.mode }
    /// The split's reservation item, never the sidebar (which lives in `foldHost`).
    private var sidebarItem: NSSplitViewItem? {
        splitController?.splitViewItems.first { $0.viewController === reservation }
    }
    private var sidebarTrailing: Bool { BrowserAppearanceSettings.shared.sidebarSide == .trailing }
    private let pageHost = SplitHostViewController()
    private let pageColumn = NSViewController()
    /// The window's toast at the page column's bottom: Restore after a close, Show after a move
    /// (`mac-tab-selection` D6, D7). Above the card, so it outlives Tab Overview closing.
    let toast = WindowToast()
    private var toastBottom: NSLayoutConstraint?
    private var toastWidth: NSLayoutConstraint?
    /// The page card (`mac-card-chrome` D1): inset in a frame of window ground, which
    /// `frameDrag` (behind it) turns into a drag and zoom area.
    private let pageSurface = PageSurfaceView()
    private let frameDrag = WindowFrameDragView()
    /// Leading, trailing, top, bottom: the card's insets from the page column.
    private var pageSurfacePins: [NSLayoutConstraint] = []
    /// Where a travelling fold holds the card's near edge, from the window's sidebar-side edge.
    private var foldCardNearEdge: CGFloat?
    /// Places the window's one address field over the active pane (`mac-card-chrome` D4).
    private var addressOverlay: AddressOverlayView?
    /// Raised by ⌘L, the current row or ⌘T over a Start Page tab; it stays
    /// up until put away (Escape, ⌘L, the cover, Return, a tab switch, focus leaving).
    private var addressRaised = false
    /// The field was raised over a blank tab (Start Page style).
    private var addressRaisedOverBlank = false
    /// The blank New Tab whose resting field last took focus. Showing another one focuses it.
    private weak var restingFocusSession: BrowserSession?
    /// The active pane's top-trailing corner: popovers anchor here while the field is away.
    private let paneCornerAnchor = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
    private(set) var spaceSwipeMonitor: SpaceSwipeMonitor?
    private var spaceSwipeHoldsOverlay = false
    var pageSurfaceView: NSView { pageSurface }
    var pageContentView: NSView { page.contentClipView }
    private var sidebarHeaderPins: [NSLayoutConstraint] = []
    private let dialogSessions = NSHashTable<BrowserSession>.weakObjects()
    private var page: PageCardViewController { pageHost.activeCard }
    weak var splitCatalog: SpaceCatalog?
    var onSplitCommand: ((Session2Split.Layout, [UUID]?) -> Void)?
    var onSplitTabMenuCommand: ((SplitTabMenuCommand) -> Void)?
    var onUnsplitCommand: (() -> Void)?
    var onNewSplit: (() -> Void)?
    /// A site shortcut's key or menu item (`mac-site-shortcuts` D3, D5).
    var onSiteShortcut: ((SiteShortcut) -> Void)?
    /// A sidebar tab dropped on the page: the page under the pointer splits (`mac-sidebar-drag-split`).
    /// False when the workspace refused it.
    var onDropTab: ((UUID, SplitDropZone) -> Bool)?
    /// The tab overview's split: these tabs in this layout, the last argument active (`mac-tab-overview`).
    var onOverviewSplit: (([UUID], Session2Split.Layout, UUID) -> Bool)?
    private var closed = false
    private var addressDetached = false
    private var refreshScheduled = false
    private var trackingGeneration = 0
    private var browserToolbar: BrowserToolbarController!
    enum CommandBarMode { case suggestions, tabs }
    private var recentTabIDs: [UUID] = []
    private var commandBarMode = CommandBarMode.suggestions
    var tabsModeProvider: (() -> [CommandBarTab])?
    private var commandBar: CommandBarPanelController?
    let libraryState = LibraryState()
    private(set) var libraryController: LibraryViewController?
    private weak var libraryReturnResponder: NSResponder?
    private var openingLibraryItems = false
    private var presentedLibrarySection: LibrarySection?
    #if DEBUG
    var sidebarForTesting: SidebarViewController { sidebar }
    var libraryDownloadsForTesting: DownloadCoordinator?
    var serversPopoverForTesting: NSPopover? { serversPopover }
    var serversPopoverModelForTesting: LocalServersGridModel { serversPopoverModel }
    var libraryPageHostForTesting: NSView { pageHost.view }
    var startPageForTesting: StartPageModel { startPage }
    #endif
    let tabOverview = TabOverviewController()
    private var overviewGestureMonitor: Any?
    /// While Tab Overview shows: mouse moves over it never reach the page beneath.
    private var overviewPointerMonitor: Any?
    private var overviewMagnification: CGFloat = 0
    private var splitRefreshInProgress = false
    /// A pinch that opens or closes the overview once released past this amount.
    private static let overviewPinchAmount: CGFloat = 0.15
    /// What letting go of a pinch would do: pinching in steps out (zoomed pane → split → all
    /// tabs), pinching out steps in (all tabs → page, split → zoomed pane).
    enum PinchOutcome: Equatable { case showTabs, closeTabs, zoomPane(UUID), unzoomPane }
    private var pinchFeedback = FeedbackRegion<PinchOutcome?>()
    private var pinchPane: UUID?
    private(set) var shieldsPopover: NSPopover?
    #if DEBUG
    /// Hosted tests keep the real popover open while the app is inactive.
    var shieldsPopoverBehaviorForTesting: NSPopover.Behavior?
    private(set) weak var shieldsPopoverAnchorViewForTesting: NSView?
    #endif
    private let startPage = StartPageModel()
    private struct LibraryIdentity: Equatable {
        var profileID: UUID?
        var isPrivate: Bool
    }

    private var favoriteCache: [CommandBarLocation] = []
    private var historyCache: [CommandBarLocation] = []
    private var historyQuery: String?
    private var libraryIdentity: LibraryIdentity?
    private var rankGeneration = 0
    private var startPageGeneration = 0

    var session: BrowserSession { boundSession }

    /// Close target for ⌘W. An essential selection is not a sidebar row, so it is stored beside the rows.
    private var closeTargetID: UUID?

    /// The window's actual selection: an essential, or the selected space row. Nil on an empty space.
    var closableTabID: UUID? {
        closeTargetID ?? spaceTabRows.first { $0.isSelected }?.id
    }

    private(set) var sidebarPresentationCount = 0
    private(set) var sidebarModel = SidebarModel.empty
    private(set) var sidebarPolicy = SidebarWidthPolicy()
    private var sidebarExpandedWidth: CGFloat {
        SidebarWidthPolicy.clamp(sidebarPolicy.expandedWidth, windowWidth: window?.frame.width)
    }
    private let sidebarWidths: SidebarWidthStore
    private var applyingWidth = false
    private var adoptingWidth = false
    private var pendingSidebarWidth: CGFloat?
    private var pendingSidebarModel: SidebarModel?
    private var chromeRefreshDeferred = false
    private var commandRefreshDeferred = false

    /// True while the sidebar travels or its reservation is being committed.
    var sidebarMotionActive: Bool { applyingWidth || foldHost?.inFlight == true }
    private var splitResizeObserver: NSObjectProtocol?
    private weak var splitController: BrowserSplitViewController?
    private(set) var linkPreview: LinkPreviewPresenter!
    private weak var linkWorkspace: BrowserWorkspace?

    init(
        session: BrowserSession,
        windowID: UUID? = nil,
        spaceKey: SpaceKey? = nil,
        showsCatalogTab: Bool = false,
        sidebarWidths: SidebarWidthStore = .app,
        compactClock: (any CompactClock)? = nil
    ) {
        self.boundSession = session
        self.recentTabIDs = [session.id]
        self.windowID = windowID
        self.spaceKey = spaceKey
        self.showsCatalogTab = showsCatalogTab
        self.sidebarWidths = sidebarWidths
        if let windowID, !session.isPrivate {
            sidebarPolicy = sidebarWidths.policy(for: windowID)
        }
        let window = SplitAwareWindow(
            contentRect: NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: ChromeTokens.Arc.windowMinSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = Self.displayTitle(session.title, isPrivate: session.isPrivate)
        if let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            window.setFrame(visible, display: false)
        }
        window.minSize = ChromeTokens.Arc.windowMinSize
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isOpaque = true
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            window.backgroundColor = ChromeTokens.Arc.windowGround
        }
        window.isReleasedWhenClosed = false
        // Browser windows are restored from the session file, never from AppKit's snapshot.
        window.isRestorable = false
        // Native tab groups cannot share Rain's per-window titlebar accessory.
        // This also excludes explicit Merge All Windows, not just automatic tabbing.
        window.tabbingMode = .disallowed
        if session.isPrivate {
            window.disableSnapshotRestoration()
        }
        super.init(window: window)
        #if DEBUG
        if TestHostIsolation.isUITestLaunch,
           let token = ProcessInfo.processInfo.environment["RAIN_UI_TEST_ISOLATION"] {
            window.setAccessibilityIdentifier("rain.ui-test.isolated.\(token)")
        }
        #endif
        linkPreview = LinkPreviewPresenter(page: page, window: window)
        linkPreview.concealDestination = { [weak self] concealed in
            self?.concealAdoptedDestination(concealed)
        }
        linkPreview.install()
        linkPreview.inputGated = { [weak self] in self?.foldHost?.pageGatesPointer == true }
        pageHost.pointerGated = { [weak self] in self?.foldHost?.pageGatesPointer == true }
        window.delegate = self
        installSplit()
        window.onFirstResponderChange = { [weak self] in self?.pageHost.activateFocusedPane() }
        if splitController != nil {
            compactInput = CompactModeInput(window: window, sidebar: sidebar, clock: compactClock ?? SystemCompactClock())
            compactInput.sidebarWidth = { [weak self] in self?.sidebarExpandedWidth ?? SidebarWidthPolicy.defaultExpanded }
            compactInput.isSidebarVisible = { [weak self] in self?.foldHost?.overlay.isHidden == false }
            // Set before the space-swipe monitor wraps it.
            compactMode.onStateChange = { [weak self] in self?.compactStateChanged() }
            wireFoldHost()
        }
        if splitController != nil {
            browserToolbar = BrowserToolbarController(owner: self)
            installWindowButtonTracking()
            installPageToolbar()
        }
        applySidebarSide()
        applySidebarPresentation(animated: false)
        appearanceObserver = NotificationCenter.default.addObserver(forName: BrowserAppearanceSettings.didChange,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applySidebarSide()
                    self?.page.syncFindBar()
                    self?.updateAddressPresentation()
                }
            }
        // Reduce Motion changing mid-fold finishes the fold rather than mixing two policies.
        reduceMotionObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.foldHost?.settleNow() }
            }
        wireToolbar()
        wireSidebar()
        installSpaceSwipeMonitor()
        wireStartPage()
        page.onCardFrameChange = { [weak self] in
            guard let self, !self.sidebarMotionActive else { return }
            self.commandBar?.reposition()
        }
        installTabOverview()
        show(session)
        installTracking()
        applyChrome()
        restoreCompactMode()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("BrowserWindowController is created in code")
    }

    /// The toolbar's servers button: this Mac's servers in a popover, and the way to the full page.
    func showLocalServersPopover(from button: NSButton) {
        guard !closed, canInteract?() != false, window?.attachedSheet == nil else { return }
        foldHost?.settleNow()
        if let serversPopover, serversPopover.isShown { serversPopover.performClose(nil); return }
        // A transient popover closes on the mouse-down that hits this button: that click closes it.
        if let closed = serversPopoverClosedAt, Date().timeIntervalSince(closed) < 0.3 { return }
        LocalServersMonitor.shared.refresh(sweepingAfter: .seconds(10))
        let model = serversPopoverModel
        model.onOpen = { [weak self] id, newTab in self?.openLocalServer(id, newTab: newTab) }
        model.onCopy = { id in
            guard let server = LocalServersMonitor.shared.servers.first(where: { LocalServerTileItem.id(port: $0.port) == id }) else { return }
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(server.url.absoluteString, forType: .string)
        }
        model.onShowAll = { [weak self] in
            self?.serversPopover?.performClose(nil)
            self?.showLibrary(.servers)
        }
        if serversIconListener == nil {
            serversIconListener = LocalServerIcons.shared.addListener { [weak self] in self?.updateServersPopover() }
        }
        updateServersPopover()
        let hosting = NSHostingController(rootView: LocalServersPopover(model: model))
        hosting.sizingOptions = [.preferredContentSize]
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = hosting
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: button.isFlipped ? .maxY : .minY)
        serversPopover = popover
        // Opened with the pointer, no row starts highlighted; Tab still walks the rows.
        hosting.view.window?.makeFirstResponder(nil)
        DispatchQueue.main.async { [weak hosting] in hosting?.view.window?.makeFirstResponder(nil) }
        // Anchored in the sidebar's footer: a peeking sidebar stays out while it is open.
        if compactInput != nil, !serversPopoverHolds {
            serversPopoverHolds = true
            compactMode.holdBegan(.popover)
        }
        if let serversPopoverCloseObserver { NotificationCenter.default.removeObserver(serversPopoverCloseObserver) }
        serversPopoverCloseObserver = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification,
                                                                             object: popover, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.serversPopoverClosedAt = Date()
                if self.serversPopoverHolds, self.compactInput != nil {
                    self.serversPopoverHolds = false
                    self.compactMode.holdEnded(.popover)
                }
            }
        }
        followServersWhilePopoverShown()
    }
    private var serversPopover: NSPopover?
    private var serversPopoverClosedAt: Date?
    private var serversPopoverHolds = false
    private var serversPopoverCloseObserver: NSObjectProtocol?
    private let serversPopoverModel = LocalServersGridModel()
    private var serversIconListener: UUID?
    private var followingServers = false

    /// One observation at a time, for as long as the popover shows.
    private func followServersWhilePopoverShown() {
        guard !closed, serversPopover?.isShown == true, !followingServers else { return }
        followingServers = true
        withObservationTracking { _ = LocalServersMonitor.shared.servers } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.followingServers = false
                self.updateServersPopover()
                self.followServersWhilePopoverShown()
            }
        }
    }

    private func closeServersPopover() {
        serversPopover?.close()
        serversPopover = nil
        if let serversPopoverCloseObserver { NotificationCenter.default.removeObserver(serversPopoverCloseObserver) }
        serversPopoverCloseObserver = nil
        if let serversIconListener { LocalServerIcons.shared.removeListener(serversIconListener) }
        serversIconListener = nil
    }

    private func updateServersPopover() {
        let items = LocalServersMonitor.shared.servers.map(LocalServerTileItem.init(server:))
        if items != serversPopoverModel.servers { serversPopoverModel.servers = items }
        var icons: [UUID: NSImage] = [:]
        for item in items {
            if let image = LocalServerIcons.shared.image(for: item.server) { icons[item.id] = image }
        }
        if icons.keys != serversPopoverModel.icons.keys || icons.contains(where: { serversPopoverModel.icons[$0.key] !== $0.value }) {
            serversPopoverModel.icons = icons
        }
    }

    /// A New Tab goes to the server in place; any other page keeps its tab.
    private func openLocalServer(_ id: UUID, newTab: Bool) {
        guard let server = LocalServersMonitor.shared.servers.first(where: { LocalServerTileItem.id(port: $0.port) == id }) else { return }
        serversPopover?.performClose(nil)
        if newTab || session.showingPage || libraryController != nil {
            linkWorkspace?.openLinkInNewTab(server.url, from: self)
        } else {
            session.addressText = server.url.absoluteString
            submitAddress()
        }
    }

    /// Tab Activity's model for this window's workspace (mac-tab-activity). Go to Tab closes the
    /// Library, then shows the tab: a tile through its grid, any other tab wherever it is.
    private func makeTabActivityModel() -> TabActivityModel? {
        guard let workspace = linkWorkspace else { return nil }
        let model = TabActivityModel(workspace: workspace)
        model.onGoTo = { [weak self] id in
            // A turn later: Return and double-click arrive inside the table's own callback,
            // and going there removes the table.
            DispatchQueue.main.async { [weak self] in
                guard let self, let workspace = self.linkWorkspace else { return }
                do {
                    if let profile = workspace.catalog.profiles.first(where: { $0.essentials.contains { $0.id == id } }) {
                        // A tile of another profile shows through that profile's own session.
                        if self.spaceKey?.profileID != profile.id {
                            try workspace.show(space: profile.defaultSpace.key, in: self)
                        }
                        try workspace.selectEssential(id, from: self)
                    } else {
                        try workspace.reveal(tab: id, from: self)
                    }
                    self.libraryController?.close()
                } catch {
                    NSSound.beep()
                }
            }
        }
        return model
    }

    func showLibrary(_ section: LibrarySection) {
        guard !closed, canInteract?() != false, window?.attachedSheet == nil,
              let library = commandLibrary else { return }
        // The cover is laid out from settled geometry; it then rides later folds with the page.
        foldHost?.settleNow()
        if let controller = libraryController {
            if libraryState.section != section { controller.selectSection(section) }
            updateLibrarySidebar()
            return
        }
        closeCommandBar()
        browserToolbar.addressView.endEditing()
        // After the field let go: its editor is no responder to come back to.
        libraryReturnResponder = window?.firstResponder
        tabOverview.dismiss()
        linkPreview.dismiss(animated: false)
        shieldsPopover?.performClose(nil)
        passwordPresentation.dismiss()
        if let window { ReaderPresenter.shared.setLibraryCovered(true, in: window) }
        var coordinator = DownloadCoordinator.shared
        #if DEBUG
        coordinator = libraryDownloadsForTesting ?? coordinator
        #endif
        let controller = LibraryViewController(state: libraryState, library: library,
            downloads: DownloadsSource(coordinator: coordinator), host: self,
            activity: { [weak self] in self?.makeTabActivityModel() },
            canInteract: { [weak self] in self != nil && self?.closed == false && self?.canInteract?() != false })
        libraryController = controller
        pageColumn.addChild(controller)
        let covering = controller.view
        covering.translatesAutoresizingMaskIntoConstraints = false
        // Inside the fold container, so a fold pushes the Library as it pushes a page.
        let fold = foldHost.pageFold
        fold.addSubview(covering)
        NSLayoutConstraint.activate([
            covering.leadingAnchor.constraint(equalTo: fold.leadingAnchor),
            covering.trailingAnchor.constraint(equalTo: fold.trailingAnchor),
            covering.topAnchor.constraint(equalTo: fold.topAnchor),
            covering.bottomAnchor.constraint(equalTo: fold.bottomAnchor)
        ])
        controller.strip.onSection = { [weak self] in self?.showLibrary($0) }
        controller.open(section, originSpace: spaceKey, scope: .of(spaceKey: spaceKey))
        pageHost.activationSuspended = true
        pageHost.view.isHidden = true
        pageHost.view.setAccessibilityHidden(true)
        pageColumn.view.setAccessibilityChildren([covering])
        updatePaneCards()
        updateLibrarySidebar()
        window?.makeFirstResponder(controller.collectionView)
    }

    func toggleLibrary() {
        if libraryController != nil { dismissLibrary() }
        else { showLibrary(libraryState.section) }
    }

    func dismissLibrary() {
        guard let controller = libraryController else { return }
        libraryController = nil
        controller.invalidate()
        controller.view.removeFromSuperview()
        controller.removeFromParent()
        sidebar.setLibrarySections(nil, selected: nil)
        presentedLibrarySection = nil
        pageHost.activationSuspended = tabOverview.isPresented
        pageHost.view.isHidden = false
        pageHost.view.setAccessibilityHidden(false)
        pageColumn.view.setAccessibilityChildren([pageHost.view])
        updatePaneCards()
        if let window {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let visible = self.closed ? [] : self.currentSplit?.tabIDs ?? [self.session.id]
                ReaderPresenter.shared.setLibraryCovered(self.libraryController != nil, in: window,
                    restoring: Set(visible))
            }
        }
        if addressRests {
            // A New Tab's resting field takes the keyboard back, draft kept.
            restingFocusSession = nil
            updateAddressPresentation(animated: false)
        } else if libraryReturnResponder.map({ window?.makeFirstResponder($0) == true }) != true {
            window?.makeFirstResponder(session.webView ?? pageHost.view)
        }
        libraryReturnResponder = nil
    }

    private func updateLibrarySidebar() {
        guard let controller = libraryController else { return }
        let hidden = compactMode.state != .docked
        if controller.strip.sidebarHidden != hidden { controller.strip.sidebarHidden = hidden }
        guard presentedLibrarySection != libraryState.section else { return }
        presentedLibrarySection = libraryState.section
        sidebar.setLibrarySections(LibrarySection.allCases.map {
            LibrarySectionRow(title: $0.title, symbol: $0.symbol, accessibilityIdentifier: "library.section." + $0.rawValue)
        }, selected: LibrarySection.allCases.firstIndex(of: libraryState.section))
    }

    func open(_ url: URL) { open([url]) }

    func open(_ urls: [URL]) {
        guard libraryController != nil, libraryState.originSpace == spaceKey,
              !closed, canInteract?() != false, let workspace = linkWorkspace else { return }
        openingLibraryItems = true
        defer { openingLibraryItems = false; dismissLibrary() }
        for url in urls { workspace.openLinkInNewTab(url, from: self) }
    }

    override func close() {
        if libraryController != nil { dismissLibrary() }
        else { super.close() }
    }

    func configure(windowID: UUID, spaceKey: SpaceKey) {
        if self.spaceKey != spaceKey { dismissLibrary() }
        let changed = self.windowID != windowID
        self.windowID = windowID
        self.spaceKey = spaceKey
        if changed {
            sidebarPolicy = sidebarWidths.policy(for: windowID)
            restoreCompactMode()
            applySidebarPresentation(animated: false)
        }
        adoptLibraryIdentity()
    }

    /// Points the toolbar address field and the page card at `session`.
    func rebind(_ session: BrowserSession, showsCatalogTab: Bool) {
        guard !closed else { return }
        if boundSession !== session, !openingLibraryItems { dismissLibrary() }
        let changed = boundSession !== session
        if changed {
            let previous = boundSession
            DispatchQueue.main.async { [weak self, weak previous] in
                guard let self, !self.closed, let previous, !previous.closed else { return }
                self.tabOverview.snapshots.capture(previous)
            }
        }
        if changed { passwordPresentation.dismiss(); boundSession.runtime?.passwordPage?.hideSuggestions() }
        boundSession = session
        browserToolbar.addressView.bindPasswordPrompt(session.runtime?.passwordPage)
        self.showsCatalogTab = showsCatalogTab
        if changed {
            closeCommandBar()
            recentTabIDs.removeAll { $0 == session.id }
            recentTabIDs.insert(session.id, at: 0)
            trackingGeneration += 1
            // The popover belongs to the tab it was opened from; a menu-driven tab switch
            // leaves transient popovers up, so close it here.
            shieldsPopover?.performClose(nil)
            shieldsPopover = nil
            show(session)
            installTracking()
            applyLinkRouting(to: session)
        }
        adoptLibraryIdentity()
        applyChrome()
    }

    /// The workspace calls this once, after the window exists. Later rebinds route the new session.
    func installLinkRouting(workspace: BrowserWorkspace) {
        linkWorkspace = workspace
        applyLinkRouting(to: boundSession)
        linkPreview.onExpand = { [weak self] session in
            guard let self, let workspace = self.linkWorkspace else {
                session.close()
                return
            }
            self.foldHost?.settleNow()
            workspace.adoptPreview(session, from: self)
        }
        linkPreview.canSplit = { [weak self] in self?.canAddPane == true && self?.canInteract?() != false }
        linkPreview.onSplit = { [weak self] preview in
            guard let self, let workspace = self.linkWorkspace else { preview.close(); return }
            self.foldHost?.settleNow()
            workspace.adoptPreviewInSplit(preview, from: self)
        }
        linkPreview.onRoute = { [weak self] session in
            self?.applyLinkRouting(to: session)
        }
        linkPreview.onDockFloated = { [weak self] tab in
            guard let self, let workspace = self.linkWorkspace else { return }
            self.foldHost?.settleNow()
            workspace.dockFloated(tab, from: self)
        }
        linkPreview.onShowFloated = { [weak self] tab in
            guard let self, let workspace = self.linkWorkspace else { return }
            do { try workspace.selectTab(tab.id) } catch { workspace.onFailure?(error) }
        }
        // A float or preview ending gives back dialogs and the pane controls under it.
        linkPreview.onPresentationEnd = { [weak self] in
            guard let self, !self.closed else { return }
            // Ended from inside a split refresh: that refresh finishes the job.
            if !self.splitRefreshInProgress { self.refreshSplitPresentation() }
            self.pageHost.refreshControls()
        }
    }

    func openLinkPreview(_ url: URL) {
        guard !closed else { return }
        foldHost?.settleNow()
        if isCommandBarPresented { closeCommandBar() }
        if addressRaised { putAwayAddress(focusPage: false) }
        if session.pageFind.isPresented { page.dismissFind() }
        linkPreview.dismiss()
        linkPreview.page = page
        linkPreview.open(url, from: boundSession)
        pageHost.refreshControls()
    }

    private func applyLinkRouting(to session: BrowserSession) {
        guard let linkWorkspace else { return }
        LinkCommandRouter.install(on: session, workspace: linkWorkspace, window: self)
    }

    /// Installs the catalog projection. Row titles stay the ones the model already computed.
    private(set) var mediaDismissedAt: TimeInterval = 0
    private(set) var mediaTargetID: UUID?
    var sidebarMediaControl: SidebarMediaView { sidebar.mediaControl }

    func refreshTabMedia() { sidebar.refreshTabMedia() }

    func presentMedia(_ session: BrowserSession?) {
        mediaTargetID = session?.id
        sidebar.mediaControl.onDismiss = { [weak self] in
            self?.mediaDismissedAt = ProcessInfo.processInfo.systemUptime
        }
        sidebar.presentMedia(session)
    }

    func presentSidebar(_ model: SidebarModel) {
        presentSidebar(model, refreshToolbar: true)
    }

    private func presentSidebar(_ model: SidebarModel, refreshToolbar: Bool) {
        guard !closed else { return }
        // Keep command routing and background progress feeds current without
        // touching the sidebar's view tree during motion.
        sidebar.noteSpaceDestination(model.spaceKey)
        sidebarModel = model
        spaceTabRows = model.pinned.map { row($0, pinned: true) } + model.normal.map { row($0, pinned: false) }
        closeTargetID = model.closableID
        guard !sidebarMotionActive else { pendingSidebarModel = model; return }
        sidebarPresentationCount += 1
        sidebar.apply(model)
        if refreshToolbar { browserToolbar?.refresh() }
        refreshTabOverview()
    }

    /// Hiding the sidebar preserves the width that showing it restores.
    func resizeSidebar(to width: CGFloat) {
        let next = sidebarPolicy.resized(to: width)
        guard next != sidebarPolicy else { return }
        sidebarPolicy = next
        persistSidebarWidth()
        applySidebarPresentation(animated: false)
    }

    func toggleSidebarCollapsed() {
        // Never settle here: a second ⌘S reverses the fold from where it is drawn.
        cancelSpaceSwipe()
        sidebarPolicy = sidebarPolicy.isCollapsed ? sidebarPolicy.expanded() : sidebarPolicy.collapsed()
        // A hidden sidebar peeks from the edge at once (`mac-card-chrome` D5); the
        // state change presents the fold.
        let before = compactMode.state
        compactMode.setSidebarHidden(sidebarPolicy.isCollapsed)
        if compactMode.state == before { applySidebarPresentation(animated: true) }
    }

    /// First activation creates the runtime. Later calls keep it.
    func activate() {
        session.activate()
    }

    func focusAddress() {
        guard !closed, canInteract?() != false, window?.attachedSheet == nil else { return }
        dismissLibrary()
        #if DEBUG
        AddressFocusDiagnostics.focusAddress(token: session.addressFocusToken)
        #endif
        let text = addressRests ? browserToolbar.addressView.query : session.addressText
        presentCommandBar(text: text, selectAll: true)
    }

    /// ⌘T focuses an empty bar on the new tab's start page.
    func presentEmptyCommandBar() {
        guard !closed, canInteract?() != false, window?.attachedSheet == nil else { return }
        dismissLibrary()
        presentCommandBar(text: "", selectAll: false)
    }

    func presentImage(_ url: URL) {
        closeCommandBar()
        session.openImage(url)
        browserToolbar.addressView.endEditing()
    }

    func reload() {
        session.reload()
    }

    func goBack() {
        session.goBack()
    }

    func goForward() {
        session.goForward()
    }

    /// The toolbar, Tab menu and command bar share the same safe Shields presenter.
    @objc func showShieldsForThisSite(_ sender: Any?) {
        guard !closed, canInteract?() != false, hasShieldsPage else { return }
        foldHost?.settleNow()
        let button = browserToolbar.addressView.shieldsButton
        if addressOverlay?.presentation != .away, !button.isHiddenOrHasHiddenAncestor {
            presentShields(relativeTo: button.bounds, of: button)
        } else {
            layoutAddressOverlay()
            presentShields(relativeTo: paneCornerAnchor.bounds, of: paneCornerAnchor)
        }
    }

    /// One transient popover at a time, below the visible button or inside the content view.
    func presentShields(relativeTo rect: NSRect, of view: NSView) {
        guard !closed, canInteract?() != false, let window, window.isVisible else { return }
        if isCommandBarPresented { closeCommandBar() }
        let anchorView: NSView
        let anchorRect: NSRect
        if view.window === window, !view.isHiddenOrHasHiddenAncestor,
           !view.visibleRect.isEmpty, window.toolbar?.isVisible != false {
            anchorView = view
            anchorRect = rect
        } else {
            // Toolbar items can be detached, hidden or in overflow. AppKit raises
            // an exception if a popover's positioning view has no window.
            guard let content = window.contentView, content.window === window else { return }
            // Full-size content views extend behind the titlebar; stay below it.
            let bounds = content.convert(window.contentLayoutRect, from: nil).intersection(content.bounds)
            guard bounds.width > 0, bounds.height > 0 else { return }
            let insetX = min(16, bounds.width / 2)
            let insetY = min(8, bounds.height / 2)
            anchorView = content
            anchorRect = NSRect(
                x: bounds.minX + insetX,
                y: content.isFlipped ? bounds.minY + insetY : bounds.maxY - insetY - 1,
                width: 1, height: 1
            ).intersection(bounds)
        }
        shieldsPopover?.performClose(nil)
        let controller = ShieldsPopoverController(session: session) {
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)), to: nil, from: nil)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !Motion.reduceMotion
        #if DEBUG
        if let behavior = shieldsPopoverBehaviorForTesting { popover.behavior = behavior }
        #endif
        popover.contentViewController = controller
        popover.delegate = controller
        shieldsPopover = popover
        #if DEBUG
        shieldsPopoverAnchorViewForTesting = anchorView
        #endif
        popover.show(relativeTo: anchorRect, of: anchorView, preferredEdge: .minY)
        // Opened from the raised field's glyph: the field takes the keyboard back on close.
        if let shieldsCloseObserver { NotificationCenter.default.removeObserver(shieldsCloseObserver) }
        shieldsCloseObserver = nil
        guard addressRaised else { return }
        shieldsCloseObserver = NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification,
                                                                      object: popover, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed, self.addressRaised, !self.browserToolbar.addressView.editing,
                      self.addressOverlay?.presentation != .away else { return }
                let address = self.browserToolbar.addressView
                address.focusAddress(text: address.query, selectAll: false)
            }
        }
    }

    private var hasShieldsPage: Bool {
        guard let url = session.committedURL else { return false }
        return SessionTab.isCommittedWebURL(url)
    }

    func presentFind() {
        if let controller = libraryController { controller.strip.focusSearch(); return }
        foldHost?.settleNow()
        if linkPreview.session != nil { linkPreview.dismiss() }
        if addressRaised { putAwayAddress(focusPage: false) }
        closeCommandBar()
        page.presentFind()
    }
    func findNext() { page.findNext() }
    func findPrevious() { page.findPrevious() }
    func useSelectionForFind() { page.useSelectionForFind() }

    /// Validates toolbar actions from the session and the suspension gate.
    func refreshCommandAvailability() {
        guard !closed else { return }
        guard !sidebarMotionActive else { commandRefreshDeferred = true; return }
        // A queued address-focus request must not reorder a frozen browser and
        // redirect the profile-deletion sheet away from its intended window.
        if canInteract?() == false { browserToolbar?.addressView.endEditing() }
        browserToolbar?.refresh()
    }

    /// Address Return. A detached field or a frozen window does not navigate.
    func submitAddress() {
        guard !addressDetached, canInteract?() != false else { return }
        if let onSubmitAddress {
            onSubmitAddress()
        } else {
            session.submitAddress()
        }
    }

    var addressPasteboard: () -> NSPasteboard = { NSPasteboard.general }
    private lazy var addressFieldEditor: ToolbarAddressEditor = {
        // The frame-only initializer creates the text storage, layout manager and container.
        let editor = ToolbarAddressEditor(frame: .zero)
        editor.isFieldEditor = true
        editor.browser = self
        return editor
    }()

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        guard let field = client as? ToolbarAddressField,
              field === browserToolbar?.addressView.field else { return nil }
        return addressFieldEditor
    }

    var canPasteAndGo: Bool {
        !closed && !addressDetached && canInteract?() != false
            && window?.attachedSheet == nil && addressPasteboard().string(forType: .string) != nil
    }

    @discardableResult
    func navigateDroppedAddress(_ text: String) -> Bool {
        guard !closed, !addressDetached, canInteract?() != false, window?.attachedSheet == nil else { return false }
        performAddressText(text)
        return true
    }

    @objc func pasteAndGo(_ sender: Any?) {
        guard canPasteAndGo, let text = addressPasteboard().string(forType: .string) else { return }
        performAddressText(text)
    }

    private func performAddressText(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        closeCommandBar()
        commandBarMode = .suggestions
        browserToolbar.addressView.setQuery(query)
        // The address row uses Return's resolution and typed-navigation performer.
        if let address = CommandBarModel.address(for: query, engine: .current) {
            performCommandBar(.address(address), newTab: false)
        }
        browserToolbar.addressView.endEditing()
    }

    /// Drops later Return handling so a closing window cannot navigate.
    func detachAddress() {
        passwordPresentation.dismiss()
        addressDetached = true
    }

    /// Workspace teardown. Closes the bound session and ignores the window's later close callback.
    /// The page comes out of the window here. A key window's `close()` finishes on a later
    /// turn, and until then the content view would keep the web view (and its data store) alive.
    func sealForTeardown() {
        guard !closed else { return }
        dismissLibrary()
        sealingForWorkspaceTeardown = true
        // Inert first: teardown layouts must not arm the width settle or the handoff.
        closed = true
        windowButtonObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowButtonObservers = []
        foldHost?.shutdown()
        toast.dismiss(animated: false)
        shutdownTabOverview()
        browserToolbar?.addressView.endEditing()
        removeAddressClickMonitor()
        if let shieldsCloseObserver { NotificationCenter.default.removeObserver(shieldsCloseObserver) }
        shieldsCloseObserver = nil
        closeCommandBar()
        shieldsPopover?.performClose(nil)
        shieldsPopover = nil
        linkPreview.shutdown()
        if let window {
            window.orderOut(nil)
            _ = window.makeFirstResponder(nil)
        }
        browserToolbar?.shutdown()
        pageHost.shutdown()
        shutdownSidebar()
        passwordPresentation.dismiss()
        addressDetached = true
        refreshScheduled = false
        trackingGeneration += 1
        startPageGeneration += 1
        clearStartPageHooks()
        onClose = nil
        onBecameKey = nil
        onNewTab = nil
        onShouldClose = nil
        onFrameChange = nil
        onSubmitAddress = nil
        canInteract = nil
        clearSidebarHooks()
        stopWidthTracking()
        compactInput?.shutdown()
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
        appearanceObserver = nil
        if let reduceMotionObserver { NSWorkspace.shared.notificationCenter.removeObserver(reduceMotionObserver) }
        reduceMotionObserver = nil
        contentViewController = nil
        window?.contentView = nil
        if splitCatalog == nil || pageHost.ownsSession?(session) == true {
            session.close()
        }
    }

    /// Open Location (⌘L): raises the field, or puts a raised one away. A held ⌘L doesn't toggle.
    @objc func focusAddress(_ sender: Any?) {
        guard canInteract?() != false else { return }
        // A held ⌘L acts once: its repeats neither put the field away nor raise it again.
        if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
        if addressRaised, addressOverlay?.presentation != .away, !closed, browserToolbar.addressView.editing {
            putAwayAddress(focusPage: true)
            return
        }
        focusAddress()
    }
    @objc func reloadPage(_ sender: Any?) {
        guard canInteract?() != false else { return }
        reload()
    }
    @objc func goBack(_ sender: Any?) {
        guard canInteract?() != false else { return }
        goBack()
    }
    /// The sidebar band's reload door: stop while the page loads, reload otherwise.
    @objc func reloadOrStop(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        if session.showingPage && session.isPageLoading { session.stop() } else { reloadPage(sender) }
    }
    @objc func goForward(_ sender: Any?) {
        guard canInteract?() != false else { return }
        goForward()
    }

    var websiteDarkModeSiteTitle: String {
        session.runtime?.websiteDarkMode?.state == "on" ? "Turn Off for This Site" : "Turn On for This Site"
    }
    @objc func setWebsiteDarkMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = BrowserAppearanceSettings.WebsiteDarkMode(rawValue: raw) else { return }
        BrowserAppearanceSettings.shared.websiteDarkMode = mode
    }
    @objc func toggleWebsiteDarkModeForSite(_ sender: Any?) {
        guard let url = session.committedURL, SessionTab.isCommittedWebURL(url) else { return }
        guard let dark = session.runtime?.websiteDarkMode, dark.state != "native" else { return }
        let wantsOn = dark.state != "on"
        let choice: SiteDarkModeChoice = wantsOn == dark.globalIsOn ? .default : wantsOn ? .on : .off
        SiteDarkMode.shared.setChoice(choice, host: url.host ?? "", context: session.browsingContext)
    }

    @objc func stopLoading(_ sender: Any?) {
        guard !closed, canInteract?() != false, session.isPageLoading else { return }
        session.stop()
    }

    @objc func hideFindBanner(_ sender: Any?) {
        guard !closed, canInteract?() != false, session.pageFind.isPresented else { return }
        page.dismissFind()
    }

    @objc func activateNextPane(_ sender: Any?) { stepPane(1) }
    @objc func activatePreviousPane(_ sender: Any?) { stepPane(-1) }

    /// Zoom Pane (⇧⌘Return): the active pane fills the page area (mac-pane-controls D1).
    @objc func toggleZoomPane(_ sender: Any?) {
        guard !closed, canInteract?() != false, currentSplit != nil else { return }
        foldHost?.settleNow()
        pageHost.toggleZoom()
    }
    var isPaneZoomed: Bool { pageHost.zoomedID != nil }

    /// Moves the pointer over the panes (`splitPaneFrames` coordinates; nil leaves them), as
    /// the window's tracking areas report it. The controls follow after their dwell or grace.
    /// Tests use this.
    @discardableResult
    func movePanePointer(to point: CGPoint?) -> PaneControlsView {
        pageHost.movePointer(to: point)
        return pageHost.paneControls
    }

    /// A pane's hover control: that pane becomes active, then the same command as the menu.
    private func performPaneControl(_ control: PaneControl, on id: UUID) {
        guard !closed, canInteract?() != false, currentSplit?.tabIDs.contains(id) == true else { return }
        // Close leaves the active pane where it is; the others act on their pane as active.
        if control == .close { onCloseTab?(id); return }
        if control == .newPane, (currentSplit?.tabIDs.count ?? 0) >= SessionSnapshot2.maximumSplitTabCount { return }
        if session.id != id { activateSplitPane(id) }
        guard session.id == id else { return }
        switch control {
        case .newPane: newSplit(nil)
        case .zoom: toggleZoomPane(nil)
        case .float: floatPane(nil)
        case .close: break
        }
    }

    /// Float Pane: the active pane leaves its split and floats over the others, the same page
    /// unchanged (mac-pane-controls D4).
    @objc func floatPane(_ sender: Any?) {
        guard !closed, canInteract?() != false, canFloat(session), let workspace = linkWorkspace else { return }
        foldHost?.settleNow()
        if isCommandBarPresented { closeCommandBar() }
        if addressRaised { putAwayAddress(focusPage: false) }
        if session.pageFind.isPresented { page.dismissFind() }
        linkPreview.dismiss(animated: false)
        guard let floated = workspace.floatPane(from: self) else { return }
        // Its card would keep the page through a fade; the floating pane takes it now.
        pageHost.relinquish(floated.id)
        linkPreview.page = page
        linkPreview.float(floated)
        refreshSplitPresentation()
        pageHost.refreshControls()
    }

    /// A pane that shows a page can float; a blank pane or one without its page loaded can't.
    private func canFloat(_ pane: BrowserSession) -> Bool {
        !pane.isPrivate && currentSplit?.tabIDs.contains(pane.id) == true && pane.showingPage && pane.webView != nil
    }

    /// The sessions picked tabs can move to: this profile's others, in sidebar order.

    /// ⌘P: Find Session or Tab (mac-sessions D2). Taken before the page (Rain-first).
    @objc func showSessionsPalette(_ sender: Any?) { showPalette(.sessionsAndTabs) }
    /// ⇧⌘P: Command Palette.
    @objc func showCommandPalette(_ sender: Any?) { showPalette(.commands) }

    private func showPalette(_ kind: PaletteKind) {
        guard !closed, canInteract?() != false, let window, window.attachedSheet == nil else { return }
        let palette = PalettePanelController.shared
        if palette.shownKind == kind { palette.close(refocus: true); return }
        foldHost?.settleNow()
        if isCommandBarPresented { closeCommandBar() }
        if addressRaised { putAwayAddress(focusPage: false) }
        let sessions = paletteSessionsProvider?(self) ?? []
        // Commands are found and validated now, while this window is still key.
        let commands = kind == .commands ? PaletteCommands(menu: NSApp.mainMenu, for: self,
            excluding: [#selector(showSessionsPalette(_:)), #selector(showCommandPalette(_:))]) : nil
        // The palette opens over the page: the overview steps aside.
        if tabOverview.isPresented { tabOverview.dismiss() }
        let nowPlaying: (() -> [PaletteNowPlaying])? = kind == .sessionsAndTabs
            ? { [weak self] in self.flatMap { $0.paletteNowPlayingProvider?($0) } ?? [] } : nil
        palette.show(kind, over: window, sessions: sessions, commands: commands?.commands ?? [],
                     nowPlaying: nowPlaying, onToggleMedia: { [weak self] id in self?.paletteMediaToggle?(id) },
                     onSwitchKind: { [weak self] other in self?.showPalette(other) }) { [weak self] item in
            guard let self, !self.closed else { return }
            switch item {
            case let .session(session), let .more(session, _):
                // The session this window already shows (a private window's only one) stays.
                guard !session.isCurrent else { return }
                self.commandBarPerformer?(self, .space(session.space), false)
            case let .tab(tab, _):
                self.commandBarPerformer?(self, .tab(tab), false)
            case let .nowPlaying(row):
                self.commandBarPerformer?(self, .tab(row.tab), false)
            case let .command(command):
                commands?.run(command.id)
            }
        }
    }

    /// Pinching in past the threshold steps out a level, pinching out steps in a level.
    func pinchOutcome(for magnification: CGFloat) -> PinchOutcome? {
        let amount = Self.overviewPinchAmount
        if tabOverview.isPresented { return magnification > amount ? .closeTabs : nil }
        if magnification < -amount { return isPaneZoomed ? .unzoomPane : .showTabs }
        if magnification > amount, currentSplit != nil, !isPaneZoomed {
            return .zoomPane(pinchPane.flatMap { currentSplit?.tabIDs.contains($0) == true ? $0 : nil } ?? session.id)
        }
        return nil
    }

    func performPinch(_ outcome: PinchOutcome?) {
        switch outcome {
        case .showTabs: showTabs(nil)
        case .closeTabs: tabOverview.dismiss()
        case .unzoomPane: toggleZoomPane(nil)
        case let .zoomPane(id):
            if session.id != id { activateSplitPane(id) }
            if session.id == id { toggleZoomPane(nil) }
        case nil: break
        }
    }

    /// Focus Pane Left/Right/Up/Down (⌃⌘ arrows): the neighbouring pane on that side, no wrap.
    @objc func focusPaneLeft(_ sender: Any?) { focusPane(.left) }
    @objc func focusPaneRight(_ sender: Any?) { focusPane(.right) }
    @objc func focusPaneUp(_ sender: Any?) { focusPane(.up) }
    @objc func focusPaneDown(_ sender: Any?) { focusPane(.down) }
    private func focusPane(_ direction: PaneDirection) {
        guard !closed, canInteract?() != false, let split = currentSplit,
              let next = split.neighbors(of: session.id, toward: direction).first else { return }
        activateSplitPane(next)
    }

    private func stepPane(_ offset: Int) {
        guard !closed, canInteract?() != false, let split = currentSplit,
              let index = split.tabIDs.firstIndex(of: session.id) else { return }
        activateSplitPane(split.tabIDs[(index + offset + split.tabIDs.count) % split.tabIDs.count])
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool { validateUserInterfaceItem(item) }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let action = item.action, Self.folderMenuActions.contains(action) {
            let menuItem = item as? NSMenuItem
            return folderMenuAllows(action, folder: menuItem?.representedObject as? UUID, item: menuItem)
        }
        if item.action == #selector(sleepOtherTabs(_:)) {
            return !closed && canInteract?() != false && hasOtherAwakeTabs?(self) == true
        }
        if item.action == #selector(editNewTabPage(_:)) {
            return !closed && canInteract?() != false && canEditNewTabPage
        }
        if item.action == #selector(performSplitTabMenuCommand(_:)) {
            guard let command = (item as? NSMenuItem)?.representedObject as? SplitTabMenuCommand else { return false }
            return canPerformSplitTabMenuCommand(command)
        }
        if item.action == #selector(pasteAndGo(_:)) { return canPasteAndGo }
        if item.action == #selector(openSiteShortcut(_:)) { return canOpenSiteShortcut }
        if [#selector(splitGrid(_:)), #selector(splitSideBySide(_:)), #selector(splitStacked(_:)), #selector(unsplit(_:)), #selector(newSplit(_:)), #selector(balancePanes(_:))].contains(item.action) {
            guard !closed, canInteract?() != false, !session.isPrivate else { return false }
            if item.action == #selector(unsplit(_:)) || item.action == #selector(balancePanes(_:)) { return currentSplit != nil }
            if item.action == #selector(newSplit(_:)) { return canAddPane && libraryController == nil }
            return currentSplit != nil || canSplitTabs(splitCommandTabIDs)
        }

        guard !closed, canInteract?() != false else { return false }
        switch item.action {
        case #selector(setWebsiteDarkMode(_:)):
            if let menu = item as? NSMenuItem {
                menu.state = menu.representedObject as? String == BrowserAppearanceSettings.shared.websiteDarkMode.rawValue ? .on : .off
            }
            return true
        case #selector(toggleWebsiteDarkModeForSite(_:)):
            (item as? NSMenuItem)?.title = websiteDarkModeSiteTitle
            return session.committedURL.map(SessionTab.isCommittedWebURL) == true
                && session.runtime?.websiteDarkMode?.state != "native"
        case #selector(autofillPasswords(_:)):
            return session.showingPage && session.runtime?.passwordPage != nil
        case #selector(showPasswordPrompt(_:)):
            return session.runtime?.passwordPage?.hasSaveIndicator == true
        case #selector(savePasswordPrompt(_:)), #selector(copyPromptPassword(_:)),
             #selector(neverSavePassword(_:)), #selector(dismissPasswordPrompt(_:)):
            return session.runtime?.passwordPage?.prompt != nil
        case #selector(useStrongPassword(_:)):
            return session.runtime?.passwordPage?.generatedPreview != nil
        case #selector(toggleCompactMode(_:)):
            (item as? NSMenuItem)?.state = compactMode.isCompact ? .on : .off
            return true
        case #selector(stopLoading(_:)):
            return session.isPageLoading
        case #selector(hideFindBanner(_:)):
            return session.pageFind.isPresented
        case #selector(activateNextPane(_:)), #selector(activatePreviousPane(_:)):
            return currentSplit != nil
        case #selector(floatPane(_:)):
            return canFloat(session)
        case #selector(toggleZoomPane(_:)):
            (item as? NSMenuItem)?.state = isPaneZoomed ? .on : .off
            return currentSplit != nil
        case #selector(focusPaneLeft(_:)): return currentSplit?.neighbors(of: session.id, toward: .left).isEmpty == false
        case #selector(focusPaneRight(_:)): return currentSplit?.neighbors(of: session.id, toward: .right).isEmpty == false
        case #selector(focusPaneUp(_:)): return currentSplit?.neighbors(of: session.id, toward: .up).isEmpty == false
        case #selector(focusPaneDown(_:)): return currentSplit?.neighbors(of: session.id, toward: .down).isEmpty == false
        case #selector(showTabs(_:)), #selector(showSessionsPalette(_:)), #selector(showCommandPalette(_:)):
            return true
        case #selector(reloadPage(_:)), #selector(reloadPageIgnoringCache(_:)):
            return session.canReload
        case #selector(reloadOrStop(_:)):
            return (session.showingPage && session.isPageLoading) || session.canReload
        case #selector(goBack(_:)):
            return session.canGoBack
        case #selector(goForward(_:)):
            return session.canGoForward
        case #selector(exportPagePDF(_:)), #selector(savePageAs(_:)):
            return printableWebView != nil
        case #selector(sharePage(_:)):
            return canSharePage
        case #selector(focusAddress(_:)):
            return !closed
        case #selector(showShieldsForThisSite(_:)):
            return !closed && hasShieldsPage
        default:
            return true
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !closed else { return true }
        return onShouldClose?(self) ?? true
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard !closed else { return }
        onBecameKey?(self)
        adoptLibraryIdentity()
        scheduleStartPageReload()
    }

    func windowDidResignKey(_ notification: Notification) {
        cancelSpaceSwipe()
        // Device-owner authentication may temporarily take key-window status.
        passwordPresentation.hidePanel()
    }

    func windowDidMove(_ notification: Notification) {
        guard !closed else { return }
        passwordPresentation.hidePanel()
        session.runtime?.passwordPage?.hideSuggestions()
        commandBar?.reposition()
        onFrameChange?()
    }

    func windowWillStartLiveResize(_ notification: Notification) { foldHost?.settleNow() }

    func windowDidChangeBackingProperties(_ notification: Notification) { foldHost?.settleNow() }

    func windowDidResize(_ notification: Notification) {
        guard !closed else { return }
        foldHost?.settleNow()
        scheduleTitlebarControlPlacement()
        passwordPresentation.hidePanel()
        session.runtime?.passwordPage?.hideSuggestions()
        if !sidebarMotionActive {
            lockSidebarThickness()
            scheduleSidebarWidthSettle()
            applyChromeGeometry()
            commandBar?.reposition()
        }
        foldHost?.layoutOverlay()
        onFrameChange?()
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        foldHost?.settleNow()
        returnWindowButtonsToAppKit()
        applyChromeGeometry()
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        foldHost?.settleNow()
        fullScreenTransition = true
        applyChromeGeometry()
    }
    func windowDidEnterFullScreen(_ notification: Notification) {
        returnWindowButtonsToAppKit()
        scheduleTitlebarControlPlacement()
        commandBar?.reposition()
    }
    func windowDidExitFullScreen(_ notification: Notification) {
        restoreWindowButtonsAfterFullScreen()
        commandBar?.reposition()
    }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { restoreWindowButtonsAfterFullScreen() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { returnWindowButtonsToAppKit() }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        dismissLibrary()
        browserToolbar?.addressView.endEditing()
        removeAddressClickMonitor()
        if let shieldsCloseObserver { NotificationCenter.default.removeObserver(shieldsCloseObserver) }
        shieldsCloseObserver = nil
        closeCommandBar()
        linkPreview.shutdown()
        shutdownSidebar()
        windowButtonObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowButtonObservers = []
        foldHost?.shutdown()
        closed = true
        shutdownTabOverview()
        passwordPresentation.dismiss()
        addressDetached = true
        refreshScheduled = false
        trackingGeneration += 1
        startPageGeneration += 1
        browserToolbar?.shutdown()
        pageHost.shutdown()
        clearStartPageHooks()
        let close = onClose
        onClose = nil
        onBecameKey = nil
        onNewTab = nil
        onShouldClose = nil
        onFrameChange = nil
        onSubmitAddress = nil
        canInteract = nil
        clearSidebarHooks()
        stopWidthTracking()
        compactInput?.shutdown()
        if let appearanceObserver { NotificationCenter.default.removeObserver(appearanceObserver) }
        appearanceObserver = nil
        if let reduceMotionObserver { NSWorkspace.shared.notificationCenter.removeObserver(reduceMotionObserver) }
        reduceMotionObserver = nil
        if let close {
            close(self)
        } else {
            session.close()
        }
    }

    private func installSplit() {
        guard let window else { return }
        let split = BrowserSplitViewController()
        split.splitView.isVertical = true
        split.minimumThicknessForInlineSidebars = SidebarWidthPolicy.collapsedThickness
        let sidebarItem = NSSplitViewItem(viewController: reservation)
        let thickness = sidebarExpandedWidth
        sidebarItem.minimumThickness = thickness
        sidebarItem.maximumThickness = thickness
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        // The plain item's default holding priority is 250; `sidebarWithViewController:`
        // defaults to `.defaultLow + 10` (probe-verified). Without it the pane drifts
        // toward its content-fit width whenever the thickness range reopens.
        sidebarItem.holdingPriority = .defaultLow + 10
        split.thicknessLimits = thickness...thickness
        split.hidesDivider = sidebarPolicy.isCollapsed
        pageColumn.addChild(pageHost)
        pageColumn.view = NSView()
        let contentItem = NSSplitViewItem(viewController: pageColumn)
        contentItem.allowsFullHeightLayout = true
        contentItem.minimumThickness = ChromeTokens.Arc.sidebarWindowSlack
        split.addSplitViewItem(sidebarItem)
        split.addSplitViewItem(contentItem)
        splitController = split
        // The host is the content root: the split, then the sidebar overlay above it.
        let host = SidebarFoldHost(sidebar: sidebar, split: split)
        host.pageSurface = pageSurface
        foldHost = host
        window.contentViewController = host
        (split.splitView as? ChromeSplitView)?.onBeginTracking = { [weak self] in self?.foldHost?.settleNow() }
        (split.splitView as? ChromeSplitView)?.onEndTracking = { [weak self] in
            guard let self, !self.closed else { return }
            self.dividerDragActive = false
            self.noteSplitResized(ended: true)
            self.scheduleSidebarWidthSettle()
        }
        split.onDidLayout = { [weak self] in
            // Read-only inside the layout pass; the settle itself runs one turn later.
            self?.foldHost?.layoutOverlay()
            self?.scheduleSidebarWidthSettle()
            self?.scheduleChromeLayout()
        }
        // Launch focus goes to the page card, never the sidebar's site row: no ring and
        // no stray Space/Return into the command bar while a restored window settles.
        window.initialFirstResponder = pageHost.view
        installWidthTracking()
    }

    private func installPageToolbar() {
        guard let toolbar = browserToolbar else { return }
        let root = pageColumn.view
        // The frame behind the card drags and zooms the window; it is never the card's
        // ancestor, so clicks on the page don't count as clicks on window chrome.
        frameDrag.translatesAutoresizingMaskIntoConstraints = false
        frameDrag.setAccessibilityElement(false)
        root.addSubview(frameDrag)
        NSLayoutConstraint.activate([
            frameDrag.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            frameDrag.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            frameDrag.topAnchor.constraint(equalTo: root.topAnchor),
            frameDrag.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        pageSurface.wantsLayer = true
        pageSurface.layer?.cornerCurve = .continuous
        pageSurface.layer?.masksToBounds = true
        pageSurface.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(pageSurface, positioned: .above, relativeTo: frameDrag)
        let inset = ChromeTokens.Arc.cardFrame
        pageSurfacePins = [
            pageSurface.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: inset),
            pageSurface.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -inset),
            pageSurface.topAnchor.constraint(equalTo: root.topAnchor, constant: inset),
            pageSurface.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -inset),
        ]
        NSLayoutConstraint.activate(pageSurfacePins)
        // The web area rides a fold inside the card.
        let fold = foldHost.pageFold
        fold.translatesAutoresizingMaskIntoConstraints = false
        pageSurface.addSubview(fold)
        pageHost.view.translatesAutoresizingMaskIntoConstraints = false
        fold.addSubview(pageHost.view)
        NSLayoutConstraint.activate([
            fold.leadingAnchor.constraint(equalTo: pageSurface.leadingAnchor),
            fold.trailingAnchor.constraint(equalTo: pageSurface.trailingAnchor),
            fold.topAnchor.constraint(equalTo: pageSurface.topAnchor),
            fold.bottomAnchor.constraint(equalTo: pageSurface.bottomAnchor),
            pageHost.view.leadingAnchor.constraint(equalTo: fold.leadingAnchor),
            pageHost.view.trailingAnchor.constraint(equalTo: fold.trailingAnchor),
            pageHost.view.topAnchor.constraint(equalTo: fold.topAnchor),
            pageHost.view.bottomAnchor.constraint(equalTo: fold.bottomAnchor),
        ])
        toast.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(toast, positioned: .above, relativeTo: pageSurface)
        let toastBottom = toast.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -(inset + 20))
        let toastWidth = toast.widthAnchor.constraint(equalToConstant: 200)
        self.toastBottom = toastBottom
        self.toastWidth = toastWidth
        NSLayoutConstraint.activate([
            toast.centerXAnchor.constraint(equalTo: pageSurface.centerXAnchor),
            toast.heightAnchor.constraint(equalToConstant: WindowToast.height),
            toast.widthAnchor.constraint(lessThanOrEqualTo: pageSurface.widthAnchor, constant: -32),
            toastBottom,
            toastWidth,
        ])
        toastWidth.priority = .defaultHigh
        let panelContent = sidebar.chromeContentView
        panelContent.addSubview(toolbar.sidebarHeader)
        panelContent.setAccessibilityChildren([toolbar.sidebarHeader] + panelContent.subviews.filter { $0 !== toolbar.sidebarHeader })
        toolbar.sidebarHeader.translatesAutoresizingMaskIntoConstraints = false
        sidebarHeaderPins = [
            toolbar.sidebarHeader.leadingAnchor.constraint(equalTo: panelContent.leadingAnchor),
            toolbar.sidebarHeader.trailingAnchor.constraint(equalTo: panelContent.trailingAnchor),
            toolbar.sidebarHeader.topAnchor.constraint(equalTo: panelContent.topAnchor),
            toolbar.sidebarHeader.heightAnchor.constraint(equalToConstant: ChromeTokens.Arc.bandHeight),
        ]
        NSLayoutConstraint.activate(sidebarHeaderPins)
        // The field rides above the panes in the page host, so the tab overview (mounted in
        // the host later) and the Library cover it, and a fold carries it with the page.
        let overlay = AddressOverlayView(address: toolbar.addressView)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        let host = pageHost.view
        paneCornerAnchor.setAccessibilityElement(false)
        host.addSubview(paneCornerAnchor)
        host.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: host.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        overlay.coverColor = ChromeTokens.Arc.cardGround.dynamic
        overlay.onCoverClick = { [weak self] in self?.putAwayAddress(focusPage: true) }
        addressOverlay = overlay
        pageHost.onPanesLaidOut = { [weak self] in self?.layoutAddressOverlay() }
        root.setAccessibilityChildren([pageHost.view])
        scheduleChromeLayout()
    }

    private var chromeLayoutScheduled = false
    private func scheduleChromeLayout() {
        guard !closed, !sidebarMotionActive, !chromeLayoutScheduled else { return }
        chromeLayoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.chromeLayoutScheduled = false
            guard !self.closed, !self.sidebarMotionActive else { return }
            self.applyChromeGeometry()
        }
    }

    /// Lays the chrome out at the current state's resting geometry. A fold calls it
    /// at its start and again at its handoff; nothing interpolates it.
    private func applyChromeGeometry() {
        // The window resizes while the split installs, before the compact input exists.
        guard compactInput != nil else { return }
        let sidebarView = sidebar.view
        // One parent in every mode, so one reserve: the panel's controls row below the titlebar.
        let inherited = sidebarView.safeAreaInsets.top - sidebarView.additionalSafeAreaInsets.top
        let top = max(0, ChromeTokens.Arc.controlsRow - inherited)
        if abs(sidebarView.additionalSafeAreaInsets.top - top) > 0.5 {
            sidebarView.additionalSafeAreaInsets.top = top
        }
        updateLibrarySidebar()
        applyCardInsets()
        browserToolbar?.positionWindowButtons()
        // The reservation is never a second Sidebar landmark; the host orders the real one first.
        splitController?.view.setAccessibilityChildren([pageColumn.view])
    }

    /// The card's frame (`mac-card-chrome` D1): the same inset on every side, none on a
    /// docked sidebar's side (the column's padding is the gap), none in full screen. At rest
    /// it follows the split's committed reservation; while a fold travels the fold host
    /// holds the near edge, frame by frame (`mac-sidebar-fold` D2a).
    private func applyCardInsets(reserved: Bool? = nil) {
        let fullScreen = appKitOwnsWindowButtons
        let frame = fullScreen ? 0 : ChromeTokens.Arc.cardFrame
        // A fold in flight holds the card's near edge itself (the room stays collapsed).
        let near = foldCardNearEdge ?? ((reserved ?? foldHost?.reserved) != false ? 0 : frame)
        let constants = sidebarTrailing ? [frame, -near, frame, -frame] : [near, -frame, frame, -frame]
        for (pin, constant) in zip(pageSurfacePins, constants) where pin.constant != constant { pin.constant = constant }
        pageSurface.fillsScreen = fullScreen
        foldHost?.pageFold.cornerRadius = fullScreen ? 0 : ChromeTokens.Arc.cardRadius
    }

    /// How much further from the column the card's near edge sits once the room closes.
    private var cardFrameOnSidebarSide: CGFloat { appKitOwnsWindowButtons ? 0 : ChromeTokens.Arc.cardFrame }

    private func applySurfaceTint(_ transition: SidebarSurfaceTint, tracking: Bool) {
        guard !closed else { return }
        let transition = session.isPrivate ? SidebarSurfaceTint(color: ChromeTokens.privateTint) : transition
        let tint = tracking ? transition.groundColor : transition.accentColor
        window?.effectiveAppearance.performAsCurrentDrawingAppearance {
            window?.backgroundColor = ChromeTokens.Arc.windowGround
        }
        splitController?.setSurfaceTint(tint, tracking: tracking)
        page.setSurfaceTint(tint, tracking: tracking)
    }

    private func wireSidebar() {
        sidebar.onToggleLibrary = { [weak self] in self?.toggleLibrary() }
        sidebar.onSelectLibrarySection = { [weak self] index in
            guard LibrarySection.allCases.indices.contains(index) else { return }
            self?.showLibrary(LibrarySection.allCases[index])
        }
        sidebar.onSurfaceTintChange = { [weak self] transition, tracking in
            self?.applySurfaceTint(transition, tracking: tracking)
        }
        applySurfaceTint(SidebarSurfaceTint(color: sidebar.surfaceTint), tracking: false)
        sidebar.onTabDragState = { [weak self] active in
            if active { self?.compactMode.holdBegan(.tabDrag) }
            else { self?.compactMode.holdEnded(.tabDrag) }
        }
        sidebar.onDropPresence = { [weak self] present in
            guard let self, !self.closed, self.compactInput != nil else { return }
            if present {
                // Drop targeting reads settled geometry; the drag then holds the sidebar out.
                self.foldHost?.settleNow()
                self.compactMode.holdBegan(.drop)
            } else { self.compactMode.holdEnded(.drop) }
        }
        sidebar.onNewSplit = { [weak self] in self?.newSplit(nil) }
        sidebar.onNewTab = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.dismissLibrary()
            self.onNewTab?(self)
        }
        sidebar.onSelectTab = { [weak self] id in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.dismissLibrary()
            self.onSelectTab?(id)
        }
        sidebar.onCloseTab = { [weak self] id in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onCloseTab?(id)
        }
        sidebar.onShowSpace = { [weak self] key in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.dismissLibrary()
            self.onShowSpace?(self, key)
        }
        sidebar.onCloseUnpinned = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onCloseUnpinned?(self)
        }
        sidebar.onFolderCommand = { [weak self] command in
            guard let self, !self.closed, self.canInteract?() != false else { return nil }
            return self.onFolderCommand?(self, command)
        }
        sidebar.onSelectEssential = { [weak self] id in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.dismissLibrary()
            self.onSelectEssential?(id)
        }
        sidebar.commandTarget = self
        sidebar.onTabCommand = { [weak self] command, id in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onTabCommand?(command, id)
        }
        sidebar.mediaForTab = { [weak self] id in self?.linkWorkspace?.sessionForTabID(id) }
        sidebar.onDropURL = { [weak self] url in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.linkWorkspace?.openLinkInNewTab(url, from: self)
        }
        sidebar.onReorderPinned = { [weak self] id, target in
            guard let self, self.canInteract?() != false else { return }
            self.onReorderPinned?(id, target)
        }
        sidebar.onDropFavorite = { [weak self] url in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onDropFavorite?(url)
        }
        sidebar.onBeginRename = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.beginSpaceRename()
        }
        sidebar.onDidAppear = { [weak self] in
            guard let self, self.compactInput != nil, !self.sidebarMotionActive, !self.compactMode.isCompact else { return }
            self.applySidebarPresentation(animated: false)
        }
        sidebar.onNewSpace = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onNewSpace?(self)
        }
        sidebar.onCommitNewSpace = { [weak self] draft in
            guard let self, !self.closed, self.canInteract?() != false else {
                self?.showNewSpaceError(WorkspaceError.suspended)
                return
            }
            if let onCommitNewSpace = self.onCommitNewSpace {
                onCommitNewSpace(self, draft)
            } else {
                self.showNewSpaceError(WorkspaceError.invalidSource)
            }
        }
        sidebar.onRenameSpace = { [weak self] key, name in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onRenameSpace?(self, key, name)
        }
        sidebar.onBeginAppearance = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onBeginAppearance?(self)
        }
        sidebar.onUnloadSpace = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onUnloadSpace?(self)
        }
        sidebar.onDeleteSpace = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onDeleteSpace?(self)
        }
        sidebar.onMoveTab = { [weak self] id, destination in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.onMoveTab?(self, id, destination)
        }
        sidebar.owningSpaceOfTab = { [weak self] id in
            self?.onOwningSpace?(id)
        }
        sidebar.onSwipeSpace = { [weak self] direction, _ in
            guard let self, !self.closed, self.canInteract?() != false,
                  self.onSwipeSpace != nil else { return false }
            let before = self.spaceKey
            self.willCommitSpaceSwipe()
            self.onSwipeSpace?(self, direction)
            return self.spaceKey != before
        }
    }

    private func clearSidebarHooks() {
        onSelectTab = nil
        onCloseTab = nil
        onShowSpace = nil
        onCloseUnpinned = nil
        onFolderCommand = nil
        sidebar.onFolderCommand = nil
        onSelectEssential = nil
        onNewSpace = nil
        onCommitNewSpace = nil
        onRenameSpace = nil
        onBeginAppearance = nil
        onUnloadSpace = nil
        onDeleteSpace = nil
        onMoveToSpaceMenu = nil
        onTabCommandState = nil
        onMoveTab = nil
        onOwningSpace = nil
        onSwipeSpace = nil
        sidebar.owningSpaceOfTab = nil
        onTabCommand = nil
        onCloseTabs = nil
        onDropFavorite = nil
        onReorderPinned = nil
        sidebar.onReorderPinned = nil
        sidebar.onTabCommand = nil
        sidebar.onDropFavorite = nil
        sidebar.onBeginRename = nil
        sidebar.commandTarget = nil
        sidebar.onTabDragState = nil
    }

    /// Feeds the sidebar swipe machine. Tests use this instead of a trackpad.
    @discardableResult
    func receiveSpaceSwipe(
        phase: SpaceSwipeGesture.Phase,
        deltaX: CGFloat,
        deltaY: CGFloat,
        pointerInsideSidebar: Bool = true
    ) -> SpaceSwipeGesture.Result {
        sidebar.receiveSpaceSwipe(
            phase: phase,
            deltaX: deltaX,
            deltaY: deltaY,
            pointerInsideSidebar: pointerInsideSidebar
        )
    }

    /// One scroll-wheel monitor belongs to this window until close or teardown.
    var isScrollMonitorInstalled: Bool { spaceSwipeMonitor?.isScrollMonitorInstalled == true }

    /// How many times this window's sidebar ran the shared space-change transition.
    var spaceTransitionCount: Int { sidebar.spaceTransitionCount }

    /// Preserve keyboard/menu intent, including a wrap between two spaces.
    func requestSpaceSwitchDirection(_ direction: SpaceSwipeGesture.Direction?, destination: SpaceKey? = nil) {
        sidebar.requestSpaceSwitchDirection(direction, destination: destination)
    }

    /// Removes window swipe input and sidebar observers. Safe to repeat.
    func shutdownSidebar() {
        spaceSwipeMonitor?.shutdown()
        cancelSpaceSwipe()
        sidebar.shutdown()
    }

    func willCommitSpaceSwipe() { dismissLibrary() }

    /// Two fingers swipe the page; ⌘ and two fingers switch spaces, with the sidebar shown or
    /// hidden. A hidden sidebar stays hidden through the gesture
    /// and the card never moves (2026-11-10): the page changes to the new
    /// space's tab when the swipe commits.
    private var spaceSwipeEligible: Bool {
        guard !closed, !session.isPrivate, canInteract?() != false, let window,
              window.attachedSheet == nil else { return false }
        return window.isKeyWindow || AppActivation.isSuppressed
    }

    private func installSpaceSwipeMonitor() {
        guard let window, spaceSwipeMonitor == nil else { return }
        resetSpaceSwipeCard()
        let applyCompactState = compactMode.onStateChange
        compactMode.onStateChange = { [weak self] in
            guard let self else { return }
            applyCompactState?()
            self.compactInput.pointerMonitoringSuspended = self.tabOverview.isPresented
                && self.compactMode.state != .peeking
        }
        spaceSwipeMonitor = SpaceSwipeMonitor(window: window,
            windowEligible: { [weak self] in self?.spaceSwipeEligible == true },
            pointerInVisibleSidebar: { [weak self] in self?.sidebar.containsVisibleSwipePoint($0) == true },
            onSidebar: { [weak self] event in
                guard let self else { return event }
                if event.phase.contains(.began) { self.beginSpaceSwipeOverlay() }
                let result = self.sidebar.handleSpaceSwipeScroll(event)
                if event.phase.contains(.ended) || event.phase.contains(.cancelled) || !event.momentumPhase.isEmpty {
                    self.endSpaceSwipeOverlay()
                }
                return result
            },
            onWindow: { [weak self] phase, dx, dy, timestamp in
                self?.receiveWindowSpaceSwipe(phase: phase, deltaX: dx, deltaY: dy, timestamp: timestamp)
            })
    }

    private func receiveWindowSpaceSwipe(phase: SpaceSwipeGesture.Phase, deltaX: CGFloat,
                                         deltaY: CGFloat, timestamp: TimeInterval) {
        guard spaceSwipeEligible else { cancelSpaceSwipe(); return }
        if phase == .began { foldHost?.settleNow(); beginSpaceSwipeOverlay() }
        _ = sidebar.receiveSpaceSwipe(phase: phase, deltaX: deltaX, deltaY: deltaY,
            pointerInsideSidebar: false, source: .window, policyWidth: sidebarPolicy.expandedWidth,
            timestamp: timestamp)
        if phase == .ended || phase == .cancelled || phase == .momentum { endSpaceSwipeOverlay() }
    }

    private func beginSpaceSwipeOverlay() {
        foldHost?.settleNow()
        resetSpaceSwipeCard()
        // Only a compact sidebar that is already out needs holding through the swipe;
        // a hidden one stays hidden while the swipe changes spaces.
        guard !spaceSwipeHoldsOverlay, compactMode.state == .peeking else { return }
        spaceSwipeHoldsOverlay = true
        // Reuse the counted drag hold; a concurrent tab drag retains its own hold.
        compactMode.holdBegan(.tabDrag)
        compactInput.pointerMoved(to: NSEvent.mouseLocation)
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    private func endSpaceSwipeOverlay() {
        guard spaceSwipeHoldsOverlay else { return }
        spaceSwipeHoldsOverlay = false
        compactMode.holdEnded(.tabDrag)
        resetSpaceSwipeCard()
    }

    private func resetSpaceSwipeCard() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pageSurface.layer?.transform = CATransform3DIdentity
        pageSurface.layer?.opacity = 1
        CATransaction.commit()
    }

    private func cancelSpaceSwipe() {
        _ = sidebar.receiveSpaceSwipe(phase: .cancelled, deltaX: 0, deltaY: 0,
                                     source: .window, policyWidth: sidebarPolicy.expandedWidth)
        endSpaceSwipeOverlay()
        resetSpaceSwipeCard()
    }

    func makeSpaceHeaderMenu() -> NSMenu {
        sidebar.makeHeaderMenu()
    }

    func beginSpaceRename() {
        if compactMode.isCompact {
            toggleCompactMode(nil)
        }
        if sidebarPolicy.isCollapsed {
            toggleSidebarCollapsed()
        }
        sidebar.beginHeaderRename()
    }

    /// Same sidebar page as the footer "+". A collapsed or compact sidebar opens first.
    func presentNewSpace(
        profiles: [BrowserProfile],
        currentProfileID: UUID,
        suggestedName: @escaping (UUID) -> String
    ) {
        guard !closed, !session.isPrivate, canInteract?() != false else { return }
        if compactMode.isCompact {
            toggleCompactMode(nil)
        }
        if sidebarPolicy.isCollapsed {
            toggleSidebarCollapsed()
        }
        sidebar.presentNewSpace(
            profiles: profiles,
            currentProfileID: currentProfileID,
            suggestedName: suggestedName
        )
    }

    func showNewSpaceError(_ error: Error) {
        sidebar.showNewSpaceError(error)
    }

    func dismissNewSpace() {
        sidebar.dismissNewSpace()
    }

    /// The workspace assigns these after init. Stored so the sidebar can call them.
    var onSelectTab: ((UUID) -> Void)?
    var onCloseTab: ((UUID) -> Void)?
    var onShowSpace: ((BrowserWindowController, SpaceKey) -> Void)?
    var onCloseUnpinned: ((BrowserWindowController) -> Void)?
    /// A folder command from the sidebar (mac-sidebar-folders F7); a new folder comes back.
    var onFolderCommand: ((BrowserWindowController, FolderCommand) -> TabFolder?)?
    /// Sleep Other Tabs in the Tab menu (mac-tab-sleep D2).
    var onSleepOtherTabs: ((BrowserWindowController) -> Void)?
    var hasOtherAwakeTabs: ((BrowserWindowController) -> Bool)?

    @objc func sleepOtherTabs(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        onSleepOtherTabs?(self)
    }
    var onSelectEssential: ((UUID) -> Void)?
    var onNewSpace: ((BrowserWindowController) -> Void)?
    var onCommitNewSpace: ((BrowserWindowController, NewSpaceDraft) -> Void)?
    var onRenameSpace: ((BrowserWindowController, SpaceKey, String) -> Void)?
    var onBeginAppearance: ((BrowserWindowController) -> Void)?
    var onUnloadSpace: ((BrowserWindowController) -> Void)?
    var onDeleteSpace: ((BrowserWindowController) -> Void)?
    var onMoveToSpaceMenu: ((UUID) -> NSMenu)?
    var onTabCommandState: ((UUID) -> TabCommandState?)?

    @objc func moveContextTabToSpace(_ sender: NSMenuItem) {
        guard !closed, canInteract?() != false, let token = sender.representedObject as? SpaceMenuToken,
              let id = token.tabID else { return }
        onMoveTab?(self, id, token.space)
    }

    var onMoveTab: ((BrowserWindowController, UUID, SpaceKey) -> Void)?
    var onOwningSpace: ((UUID) -> SpaceKey?)?
    var onSwipeSpace: ((BrowserWindowController, SpaceSwipeGesture.Direction) -> Void)?
    var onCloseTabs: (([UUID]) -> Void)?
    var onTabCommand: ((TabCommand, UUID) -> Void)?
    var onDropFavorite: ((URL) -> Void)?
    var onReorderPinned: ((UUID, UUID?) -> Void)?

    /// Context-menu actions. The item's identifier is the command and its represented object is the tab.
    @objc func performTabCommand(_ sender: NSMenuItem) {
        guard !closed, canInteract?() != false else { return }
        if let ids = sender.representedObject as? [UUID], sender.identifier?.rawValue == TabCommand.sleep.rawValue {
            for id in ids { onTabCommand?(.sleep, id) }
            return
        }
        if let ids = sender.representedObject as? [UUID], sender.identifier?.rawValue == TabCommand.close.rawValue {
            if ids.count == 1, let id = ids.first {
                onTabCommand?(.close, id)
            } else {
                onCloseTabs?(ids)
            }
            return
        }
        guard let id = sender.representedObject as? UUID,
              let name = sender.identifier?.rawValue,
              let command = TabCommand(rawValue: name) else { return }
        onTabCommand?(command, id)
    }


    var currentSplit: Session2Split? {
        guard !session.isPrivate, showsCatalogTab, let spaceKey else { return nil }
        return splitCatalog?.space(spaceKey)?.splits.first { $0.tabIDs.contains(session.id) }
    }

    /// New Pane can add a pane: a normal window's tab, not an essential, in no split or in
    /// one with room (mac-panes D1).
    var canAddPane: Bool {
        guard !closed, !session.isPrivate, showsCatalogTab,
              let state = splitCatalog?.commandState(for: session.id), state.role != .essential else { return false }
        return (currentSplit?.tabIDs.count ?? 1) < SessionSnapshot2.maximumSplitTabCount
    }

    var canCreateSplit: Bool {
        guard !closed, !session.isPrivate, showsCatalogTab, currentSplit == nil,
              let state = splitCatalog?.commandState(for: session.id) else { return false }
        return state.role != .essential
    }

    /// Whether a tab dragged onto the page could join it, room aside (`mac-sidebar-drag-split` D4):
    /// an ordinary row of this session that isn't shown, beside ordinary rows, while the page is
    /// plainly showing (no link preview or floating page, zoom or raised address field).
    func canDropTabOnPage(_ id: UUID) -> Bool {
        guard !closed, canInteract?() != false, !session.isPrivate, showsCatalogTab, linkPreview.session == nil,
              !addressRaised, pageHost.zoomedID == nil, let spaceKey, let space = splitCatalog?.space(spaceKey) else { return false }
        let rows = space.tabs.map(\.id)
        let shown = currentSplit?.tabIDs ?? [session.id]
        return rows.contains(id) && !shown.contains(id) && shown.allSatisfy(rows.contains)
    }

    func canSplitTabs(_ ids: [UUID]) -> Bool {
        guard !closed, !session.isPrivate, showsCatalogTab, let spaceKey, let space = splitCatalog?.space(spaceKey) else { return false }
        // Pinned rows stay out of splits (mac-session-pins D2).
        let rows = space.tabs.map(\.id)
        let candidates = splitCandidates(ids, rows: rows)
        return (2...4).contains(candidates.count) && Set(candidates).count == candidates.count
            && candidates.allSatisfy { id in rows.contains(id) && !space.splits.contains { $0.tabIDs.contains(id) } }
    }

    /// Keep the adopted card concealed until the preview snapshot is removed.
    func concealAdoptedDestination(_ concealed: Bool) {
        pageHost.concealAdoptedDestination(concealed)
    }

    private var splitPresentationConfigured = false
    private struct SplitPresentationStamp: Equatable {
        let selected: ObjectIdentifier
        let panes: [ObjectIdentifier]
        let split: Session2Split?
        let showingPage: [Bool]
        let unloaded: [Bool]
        let startPagePrivate: Bool
        let startPageProfile: UUID?
        let routingWorkspace: ObjectIdentifier?
    }
    private var splitPresentationStamp: SplitPresentationStamp?

    func refreshSplitPresentation() {
        guard !closed else { return }
        splitRefreshInProgress = true
        defer { splitRefreshInProgress = false }
        if !splitPresentationConfigured {
            splitPresentationConfigured = true
            pageHost.onRemoveCard = { [weak self] card in
                guard let self, self.linkPreview.page === card else { return }
                self.linkPreview.dismiss(animated: false)
            }
            pageHost.ownsSession = { [weak self] candidate in
                guard let self else { return false }
                guard let catalog = self.splitCatalog else { return candidate === self.boundSession }
                if !self.showsCatalogTab, candidate === self.boundSession { return true }
                guard let key = self.spaceKey, let space = catalog.space(key) else { return false }
                if let showingWindow = catalog.windowShowing(key), showingWindow != self.windowID { return false }
                if self.sealingForWorkspaceTeardown,
                   let profileID = key.profileID,
                   catalog.profile(id: profileID)?.essentials.contains(where: { $0.session === candidate }) == true {
                    return true
                }
                return (space.pinnedTabs + space.tabs).contains { $0.session === candidate }
            }
            pageHost.split = { [weak self] in self?.currentSplit }
            pageHost.onSplitShown = { [weak self] shown in
                self?.splitShown = shown
                self?.updatePaneCards()
            }
            pageHost.onActivate = { [weak self] id in
                guard let self, !self.closed, self.canInteract?() != false else { return }
                self.dismissLibrary()
            self.onSelectTab?(id)
            }
            pageHost.onPaneControl = { [weak self] control, id in self?.performPaneControl(control, on: id) }
            // A raised address field sits over the active pane's top; its controls would cover
            // it. The floating pane covers every pane.
            pageHost.paneControlsBlocked = { [weak self] id in
                guard let self else { return true }
                return (self.addressRaised && id == self.session.id) || self.linkPreview.session != nil
            }
            pageHost.paneControlEnabled = { [weak self] control, id in
                guard let self else { return false }
                switch control {
                case .newPane: return (self.currentSplit?.tabIDs.count ?? 0) < SessionSnapshot2.maximumSplitTabCount
                case .float: return self.linkWorkspace?.sessionForTabID(id).map { self.canFloat($0) } ?? false
                case .zoom, .close: return true
                }
            }
            pageHost.onResize = { [weak self] divider, fraction in
                guard let self, !self.closed, self.canInteract?() != false, let split = self.currentSplit else { return }
                try? self.splitCatalog?.resize(splitID: split.id, divider: divider, to: fraction)
                self.onFrameChange?()
            }
            pageHost.canDropTab = { [weak self] id in self?.canDropTabOnPage(id) == true }
            pageHost.dropCandidate = { [weak self] id, zone in self?.splitCatalog?.dropCandidate(tab: id, on: zone) }
            // Zones read settled frames: a fold in flight finishes first (`mac-fold-motion`).
            pageHost.onDragEntered = { [weak self] in self?.foldHost?.settleNow() }
            pageHost.onDrop = { [weak self] id, zone in
                guard let self, self.canDropTabOnPage(id) else { return false }
                self.foldHost?.settleNow()
                return self.onDropTab?(id, zone) == true
            }
        }
        let tabs = spaceKey.flatMap { splitCatalog?.space($0) }.map { $0.pinnedTabs + $0.tabs } ?? []
        let panes = currentSplit?.tabIDs.compactMap { id in tabs.first { $0.id == id }?.session } ?? []
        let visible = panes.isEmpty ? [session] : panes
        // A floated tab that left this space (moved, closed) or lost its page (unloaded)
        // stops floating; while it floats, its dialogs show over it.
        if let floated = linkPreview.floatedSession,
           floated.webView == nil || !tabs.contains(where: { $0.session === floated }) {
            linkPreview.dismiss(animated: false)
        }
        let dialogVisibleIDs = Set((visible + [linkPreview.floatedSession].compactMap { $0 }).map(\.id))
        for previous in dialogSessions.allObjects where previous.pageDialogWindow === window && !dialogVisibleIDs.contains(previous.id) {
            if previous.pageDialogVisible { previous.pageDialogVisible = false }
        }
        for tabSession in tabs.map(\.session) + [session] {
            dialogSessions.add(tabSession)
            if tabSession.pageDialogWindow !== window { tabSession.pageDialogWindow = window }
            let shown = dialogVisibleIDs.contains(tabSession.id)
            if tabSession.pageDialogVisible != shown { tabSession.pageDialogVisible = shown }
        }
        let stamp = SplitPresentationStamp(selected: ObjectIdentifier(session),
            panes: panes.map(ObjectIdentifier.init), split: currentSplit,
            showingPage: visible.map(\.showingPage), unloaded: visible.map(\.presentsUnloadedSpace),
            startPagePrivate: startPage.isPrivate, startPageProfile: startPage.profileID,
            routingWorkspace: linkWorkspace.map(ObjectIdentifier.init))
        // A pane moved to another window must still reclaim its host even when
        // the catalog identities have not changed.
        if splitPresentationStamp == stamp, pageHost.ownsPresentation(of: visible),
           browserToolbar?.addressView.boundSession === session {
            PageDialogQueue.shared.pump()
            return
        }
        splitPresentationStamp = stamp
        // Panes are laid out from settled page geometry (catalog-driven changes included).
        foldHost?.settleNow()
        // A floated tab shown here, as the tab or a pane, stops floating first.
        if let floated = linkPreview.floatedSession, floated === session || panes.contains(where: { $0 === floated }) {
            linkPreview.dismiss(animated: false)
        }
        pageHost.display(session, panes: panes, startPage: startPage)
        PageDialogQueue.shared.pump()
        for pane in panes { pane.activate(); applyLinkRouting(to: pane) }
        if let address = browserToolbar?.addressView, address.boundSession !== session {
            if let previous = address.boundSession, addressOverlay?.presentation.isRestingOnNewTab == true {
                previous.addressDraft = commandBarQuery.isEmpty ? nil : commandBarQuery
            }
            address.bind(session)
            // The page shows this tab's player, if it plays (D9); another tab's view went away and paused.
            if startPage.playingItem?.id != session.startPagePlayingItem?.id { startPage.playingItem = session.startPagePlayingItem }
            // Only the active pane's page is live; another blank pane draws it inert (D2, D7).
            startPage.activeSessionID = session.id
            startPage.focused = nil
            // The customise panel belongs to the tab it was opened on.
            startPage.editing = false
            updateAddressPresentation(animated: false)
        }
        sidebar.shownSplitTabIDs = Set(currentSplit?.tabIDs ?? [])
    }

    // MARK: Folders in the Tab menu (mac-sidebar-folders F11)

    private static let folderMenuActions: Set<Selector> = [
        #selector(newFolderFromMenu(_:)), #selector(newFolderWithTab(_:)), #selector(moveTabToFolder(_:)),
        #selector(removeTabFromFolder(_:)), #selector(foldAllFolders(_:)), #selector(openAllFolders(_:)),
    ]

    /// The tabs the folder commands act on: the picked ones when several are picked in the
    /// sidebar (slice 4), else the session's selected tab. None in a private window.
    private var folderMenuTabs: [UUID] {
        let picked = sidebar.selectedTabIDs
        if !picked.isEmpty { return sidebarModel.normal.map(\.id).filter(picked.contains) }
        return sidebarModel.normal.first { $0.isSelected }.map { [$0.id] } ?? []
    }

    /// How many tabs Move Tab to Folder would move, for its title.
    var folderMenuTabCount: Int { folderMenuTabs.count }

    private var folderMenuAvailable: Bool {
        !closed && canInteract?() != false && !sidebarModel.isPrivate && spaceKey != nil
    }

    /// Whether the Tab menu shows Move Tab to Folder: the session has folders.
    var offersFolderMenu: Bool { folderMenuAvailable && !sidebarModel.folderPaths.isEmpty }

    private func folderMenuAllows(_ action: Selector, folder: UUID?, item: NSMenuItem? = nil) -> Bool {
        let model = sidebarModel
        let available = folderMenuAvailable
        let tabs = available ? folderMenuTabs : []
        let inFolders = tabs.filter { model.tabFolders[$0] != nil }
        // Titles first, so a window that takes no folder commands shows the singular ones.
        if action == #selector(newFolderWithTab(_:)) {
            item?.title = tabs.count > 1 ? "New Folder with \(tabs.count) Tabs" : "New Folder with This Tab"
        } else if action == #selector(removeTabFromFolder(_:)) {
            item?.title = inFolders.count > 1 ? "Remove \(inFolders.count) Tabs from Folder" : "Remove Tab from Folder"
        }
        guard available else { return false }
        switch action {
        case #selector(newFolderFromMenu(_:)):
            return sidebar.canMakeFolder
        case #selector(newFolderWithTab(_:)):
            let depth = tabs.first.flatMap { model.tabFolders[$0] }.map { model.outline.depth(of: $0) } ?? 0
            return !tabs.isEmpty && sidebar.canMakeFolder && depth < TabOutline.maxDepth
        case #selector(moveTabToFolder(_:)):
            guard let folder else { return false }
            return model.outline.folder(folder) != nil && tabs.contains { model.tabFolders[$0] != folder }
        case #selector(removeTabFromFolder(_:)):
            return !inFolders.isEmpty
        case #selector(foldAllFolders(_:)):
            return model.outline.folders.contains { !$0.isFolded }
        case #selector(openAllFolders(_:)):
            return model.outline.folders.contains { $0.isFolded }
        default:
            return false
        }
    }

    /// Move Tab to Folder ▸ every folder, by path, but the one a single tab is already in.
    func populateMoveToFolderMenu(_ menu: NSMenu) {
        guard folderMenuAvailable else { return }
        let tabs = folderMenuTabs
        let current = tabs.count == 1 ? sidebarModel.tabFolders[tabs[0]] : nil
        for folder in sidebarModel.folderPaths where folder.id != current {
            let item = NSMenuItem(title: folder.path, action: #selector(moveTabToFolder(_:)), keyEquivalent: "")
            item.representedObject = folder.id
            menu.addItem(item)
        }
    }

    /// Runs a folder command from the menu through the sidebar, so a folder it makes is
    /// named in place.
    private func runFolderMenu(_ sender: Any?, _ command: ([UUID]) -> FolderCommand?) {
        let item = sender as? NSMenuItem
        guard let action = item?.action, folderMenuAllows(action, folder: item?.representedObject as? UUID),
              let command = command(folderMenuTabs) else { return }
        sidebar.runFolderCommand(command)
    }

    @objc func newFolderFromMenu(_ sender: Any?) { runFolderMenu(sender) { _ in .newFolder(holding: [], inside: nil) } }
    @objc func newFolderWithTab(_ sender: Any?) { runFolderMenu(sender) { tabs in tabs.isEmpty ? nil : .newFolder(holding: tabs, inside: nil) } }
    @objc func moveTabToFolder(_ sender: Any?) {
        guard let folder = (sender as? NSMenuItem)?.representedObject as? UUID else { return }
        runFolderMenu(sender) { tabs in .moveTabs(tabs.filter { self.sidebarModel.tabFolders[$0] != folder }, into: folder) }
    }
    @objc func removeTabFromFolder(_ sender: Any?) {
        runFolderMenu(sender) { tabs in .removeFromFolder(tabs.filter { self.sidebarModel.tabFolders[$0] != nil }) }
    }
    @objc func foldAllFolders(_ sender: Any?) { runFolderMenu(sender) { _ in .setAllFolded(true) } }
    @objc func openAllFolders(_ sender: Any?) { runFolderMenu(sender) { _ in .setAllFolded(false) } }

    @objc func splitGrid(_ sender: Any?) { performSplit(.grid) }
    @objc func splitSideBySide(_ sender: Any?) { performSplit(.sideBySide) }
    @objc func splitStacked(_ sender: Any?) { performSplit(.stacked) }
    @objc func unsplit(_ sender: Any?) {
        guard !closed, canInteract?() != false, !session.isPrivate else { return }
        onUnsplitCommand?()
    }
    /// View ▸ Split ▸ Site Shortcuts: the item's site beside the current tab, or hidden again.
    /// A held key acts once, since a second press hides what the first showed.
    @objc func openSiteShortcut(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        openSiteShortcut(item, event: NSApp.currentEvent)
    }

    /// `event` is the key that chose it, if a key did.
    func openSiteShortcut(_ item: NSMenuItem, event: NSEvent?) {
        if let event, event.type == .keyDown, event.isARepeat { return }
        guard let shortcut = SiteShortcutMenu.shared.shortcut(for: item), canOpenSiteShortcut else { return }
        foldHost?.settleNow()
        onSiteShortcut?(shortcut)
    }

    private var canOpenSiteShortcut: Bool {
        !closed && canInteract?() != false && libraryController == nil && !overviewShown && window?.attachedSheet == nil
    }

    /// New Pane (⌘Return).
    @objc func newSplit(_ sender: Any?) {
        guard !closed, canInteract?() != false, canAddPane, libraryController == nil else { return }
        foldHost?.settleNow()
        onNewSplit?()
    }
    /// Balance Panes (⌃⌘=): the same layout again, which gives every pane an equal share.
    @objc func balancePanes(_ sender: Any?) {
        guard !closed, canInteract?() != false, !session.isPrivate, let current = currentSplit else { return }
        foldHost?.settleNow()
        onSplitCommand?(current.layout, nil)
    }
    /// Ends a divider drag driven through `dragSplitDivider` (the mouse-up of a real drag).
    func endSplitDividerDrag() { pageHost.endDividerDrag() }
    private func splitCandidates(_ ids: [UUID], rows: [UUID]) -> [UUID] {
        if ids.count == 1, let index = rows.firstIndex(of: ids[0]), rows.count >= 2 {
            return [ids[0], rows[(index + 1) % rows.count]]
        }
        return ids
    }

    private var splitCommandTabIDs: [UUID] {
        let selected = sidebar.selectedTabIDs
        // Pinned rows stay out of splits (mac-session-pins D2).
        let rows = spaceTabRows.filter { !$0.isPinned }.map(\.id)
        return splitCandidates(selected.isEmpty ? [session.id] : rows.filter { selected.contains($0) }, rows: rows)
    }

    private func performSplit(_ layout: Session2Split.Layout) {
        guard !closed, canInteract?() != false, !session.isPrivate else { return }
        foldHost?.settleNow()
        if currentSplit != nil { onSplitCommand?(layout, nil) }
        else {
            let ids = splitCommandTabIDs
            guard canSplitTabs(ids) else { return }
            onSplitCommand?(layout, ids)
        }
    }
    @objc func splitSelectedTabs(_ sender: NSMenuItem) {
        guard let ids = sender.representedObject as? [UUID], canSplitTabs(ids), canInteract?() != false else { return }
        onSplitCommand?(.grid, ids)
    }
    var tabMenuSplits: [Session2Split] {
        guard !session.isPrivate, let spaceKey else { return [] }
        return splitCatalog?.space(spaceKey)?.splits ?? []
    }

    func canPerformSplitTabMenuCommand(_ command: SplitTabMenuCommand) -> Bool {
        guard !closed, canInteract?() != false, !session.isPrivate, showsCatalogTab,
              let catalog = splitCatalog, let spaceKey, let space = catalog.space(spaceKey) else { return false }
        let splitID: UUID
        switch command {
        case let .create(ids, _): return canSplitTabs(ids)
        case let .add(tab, id): return space.splits.contains { $0.id == id } && catalog.canAdd(tab: tab, toSplit: id)
        case let .remove(tab, id): return space.splits.contains { $0.id == id } && catalog.canRemove(tab: tab, fromSplit: id)
        case let .swap(tab, other, id): return space.splits.contains { $0.id == id } && catalog.canSwap(tab: tab, with: other, inSplit: id)
        case let .layout(id, layout):
            return space.splits.contains { $0.id == id && (layout != .grid || $0.tabIDs.count >= 3) }
        case let .unsplit(id): splitID = id
        }
        return space.splits.contains { $0.id == splitID }
    }

    @objc func performSplitTabMenuCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? SplitTabMenuCommand,
              validateMenuItem(sender) else { return }
        onSplitTabMenuCommand?(command)
    }

    /// In a split each pane is its own card and the page card steps back, so the gaps show
    /// the window frame (`mac-pane-controls` 1.5). The Library and the tab overview cover the
    /// panes and keep the card's ground.
    private var splitShown = false
    private var overviewShown = false
    private func updatePaneCards() {
        let cards = splitShown && libraryController == nil && !overviewShown
        pageSurface.holdsPanes = cards
        foldHost?.pageFold.holdsPanes = cards
    }

    var splitPaneFrames: [UUID: CGRect] { pageHost.paneFrames }
    /// The landing outline of a tab dragged over the page, in `splitPaneFrames` coordinates.
    var splitDropPreviewFrame: CGRect? { pageHost.dropPreviewFrame }
    /// The note a dragged tab that can't land shows on the page (`mac-sidebar-drag-split` D7).
    var splitDropNote: SplitDropNote.Kind? { pageHost.dropNoteShown }
    var splitLayoutBounds: CGRect { pageHost.layoutBounds }
    func dragSplitDivider(_ divider: SplitDivider, to point: NSPoint) {
        foldHost?.settleNow()
        pageHost.drag(divider, at: point)
    }
    func activateSplitPane(_ id: UUID) { pageHost.activatePane(id) }
    var toolbarAddress: ToolbarAddressView { browserToolbar.addressView }
    var addressPresentation: AddressOverlayView.Presentation { addressOverlay?.presentation ?? .away }
    var sidebarWindowControls: NSView { browserToolbar.sidebarHeader }
    var sidebarPanelView: NSView { sidebar.columnSurface }

    private func show(_ session: BrowserSession) {
        startPage.note(isPrivate: session.isPrivate, profileID: session.isPrivate ? nil : spaceKey?.profileID)
        refreshSplitPresentation()
        scheduleStartPageReload()
    }

    private func installTracking() {
        guard !closed else { return }
        let generation = trackingGeneration
        let tracked = boundSession
        withObservationTracking {
            _ = tracked.title
            _ = tracked.progress
            _ = tracked.isPageLoading
            _ = tracked.canGoBack
            _ = tracked.canGoForward
            _ = tracked.canReload
            _ = tracked.loadError
            _ = tracked.protectionError
            _ = tracked.runtime
            _ = tracked.showingPage
            _ = tracked.pageCrashed
            _ = tracked.failedLoad
            _ = tracked.addressFocusToken
            _ = tracked.cameraCaptureState
            _ = tracked.microphoneCaptureState
            _ = tracked.connectionSecurity
            _ = tracked.committedURL
            _ = ShieldSettingsRevisions.shared.updateCount
            _ = tracked.addressText
            _ = tracked.pageFind
            _ = tracked.presentsUnloadedSpace
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.trackingGeneration else { return }
                self.scheduleRefresh()
            }
        }
    }

    private func scheduleRefresh() {
        guard !closed else { return }
        installTracking()
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.refreshScheduled = false
            self.applyChrome()
        }
    }

    /// A New Tab card's picture in the overview (`mac-new-tab-style` "Overview pictures follow
    /// the style"): what that tab shows in the style in effect, at its own size, a split pane's
    /// share included. Only a tab's own page on screen is taken live, and only for that tab:
    /// every other New Tab is drawn off screen, idle, so one tab's player, dim or focus ring
    /// never reaches another's card. `showsField`: the card stands for this tab (in a split only
    /// the active pane shows the resting field). Pictures are kept by key until the start
    /// page's content changes; `fresh` retakes a live page (the zoom starts from it).
    private func overviewNewTabPicture(for id: UUID, showsField: Bool, fresh: Bool) -> NSImage? {
        guard !closed, let window else { return nil }
        let appearance = window.effectiveAppearance
        let style = startPage.newTabStyle
        let size = newTabPictureSize(for: id)
        let tint = (startPage.spaceTint?() ?? .controlAccentColor).usingColorSpace(.sRGB).map {
            String(format: "%.3f %.3f %.3f", $0.redComponent, $0.greenComponent, $0.blueComponent)
        } ?? ""
        func key(live: Bool) -> StartPagePicture.Key {
            StartPagePicture.Key(isPrivate: startPage.isPrivate, profileID: startPage.profileID,
                                 dark: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua, tint: tint,
                                 size: NSSize(width: size.width.rounded(), height: size.height.rounded()),
                                 scale: window.backingScaleFactor, style: style,
                                 showsField: style == .startPage || showsField, liveTab: live ? id : nil)
        }
        let width = TabOverviewSnapshotStore.snapshotWidth
        // Only the Start Page style draws on the tab's own card; the resting field is the window's.
        // A private window's live page is bare (its field and note are the window's): never taken live.
        if !startPage.isPrivate, let host = linkWorkspace?.sessionForTabID(id)?.pageCardHost {
            let live = key(live: true)
            if !fresh, let kept = startPagePictures.first(where: { $0.key == live }) { return kept.image }
            if let image = host.startPageSnapshot(width: width) {
                keepStartPagePicture(image, live)
                return image
            }
        }
        let idle = key(live: false)
        if let kept = startPagePictures.first(where: { $0.key == idle }) { return kept.image }
        guard let image = StartPagePicture.render(startPage, size: size, style: style, showsField: idle.showsField,
                                                  appearance: appearance, width: width,
                                                  scale: window.backingScaleFactor) else { return nil }
        keepStartPagePicture(image, idle)
        return image
    }
    private var startPagePictures: [(image: NSImage, key: StartPagePicture.Key)] = []

    private func keepStartPagePicture(_ image: NSImage, _ key: StartPagePicture.Key) {
        startPagePictures.removeAll { $0.key == key }
        startPagePictures.append((image, key))
        // Each divider position is a new size: keep the latest few.
        if startPagePictures.count > 8 { startPagePictures.removeFirst(startPagePictures.count - 8) }
    }

    /// A tab's page size: its pane's share in a split of this space, else the whole page.
    private func newTabPictureSize(for id: UUID) -> NSSize {
        let bounds = pageHost.layoutBounds
        if let split = tabMenuSplits.first(where: { $0.tabIDs.contains(id) }),
           let frame = split.frames(in: bounds, gap: ChromeTokens.splitGap)[id] {
            return frame.size
        }
        return bounds.size
    }

    /// Anything the start page shows drops the kept picture when it changes.
    private func trackStartPagePicture() {
        guard !closed else { return }
        let model = startPage
        withObservationTracking {
            _ = (model.isPrivate, model.profileID, model.favorites, model.reading, model.playlist, model.suggestions,
                 model.recentlyClosed, model.settings, model.background, model.faviconRevision, model.newTabStyle,
                 LocalServersMonitor.shared.servers)
        } onChange: { [weak self] in
            // Drop them at once: a change and the overview can come in the same turn.
            MainActor.assumeIsolated { self?.startPagePictures.removeAll() }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.trackStartPagePicture()
                // An open overview takes its New Tab pictures again (a style change in Settings).
                if self.tabOverview.isPresented { self.refreshTabOverview() }
            }
        }
    }

    private func applyChrome() {
        guard !closed, let window else { return }
        guard !sidebarMotionActive else { chromeRefreshDeferred = true; return }
        handLaunchFocusToPage()
        updateAddressPresentation()
        browserToolbar.addressView.bindPasswordPrompt(session.runtime?.passwordPage)
        if let id = closableTabID {
            sidebar.noteProgress(session.progress, tabID: id)
        }
        refreshCommandAvailability()
        page.syncFindBar()
        let title = Self.displayTitle(session.title, isPrivate: session.isPrivate)
        if window.title != title {
            window.title = title
        }
        guard let id = closableTabID else { return }
        let rowLabel = rowTitle(session)
        guard sidebar.title(for: id) != rowLabel else { return }
        sidebar.updateTitle(rowLabel, for: id)
        patchSidebarTitle(rowLabel, id: id)
        if let index = spaceTabRows.firstIndex(where: { $0.id == id }) {
            spaceTabRows[index].title = rowLabel
        }
    }

    private func patchSidebarTitle(_ title: String, id: UUID) {
        func patch(_ items: inout [SidebarModel.Item]) {
            guard let index = items.firstIndex(where: { $0.id == id }) else { return }
            items[index].title = title
        }
        patch(&sidebarModel.pinned)
        patch(&sidebarModel.normal)
        patch(&sidebarModel.essentials)
    }

    private func row(_ item: SidebarModel.Item, pinned: Bool) -> SpaceTabRow {
        SpaceTabRow(
            id: item.id,
            title: item.title,
            isPinned: pinned,
            isSelected: item.isSelected,
            isLoaded: item.isLoaded
        )
    }

    private func persistSidebarWidth() {
        guard !session.isPrivate, let windowID else { return }
        sidebarWidths.save(sidebarPolicy, for: windowID)
    }

    /// The sidebar's resting presentation for the current mode and policy.
    private var foldTarget: SidebarFoldHost.Target {
        switch compactMode.state {
        case .docked: .docked
        case .hidden: .hidden
        case .peeking: .revealed
        }
    }

    /// The one entry point for sidebar presentation: docked, hidden, compact and revealed.
    private func applySidebarPresentation(animated: Bool) {
        guard let foldHost, compactInput != nil, !closed else { return }
        foldHost.layoutOverlay()
        foldHost.present(foldTarget, animated: animated)
    }

    private func compactStateChanged() {
        guard !closed, compactInput != nil else { return }
        compactInput.setMonitoring(compactMode.state != .docked)
        applySidebarPresentation(animated: true)
    }

    private func wireFoldHost() {
        guard let foldHost else { return }
        foldHost.reserve = { [weak self] open in self?.commitSidebarReservation(open) }
        // The traffic lights travel from where they were drawn to their new resting
        // spots on the fold's own spring.
        foldHost.followers = { [weak self] in self?.foldFollowers() ?? [] }
        foldHost.preferredWidthProvider = { [weak self] in self?.sidebarExpandedWidth ?? SidebarWidthPolicy.defaultExpanded }
        foldHost.cardFrameOnSidebarSide = { [weak self] in self?.cardFrameOnSidebarSide ?? 0 }
        foldHost.setCardNearEdge = { [weak self] edge in
            guard let self else { return }
            self.foldCardNearEdge = edge
            self.applyCardInsets()
        }
        foldHost.layoutChrome = { [weak self] _ in
            guard let self else { return }
            self.applyChromeGeometry()
            // An open command bar takes its final place at once rather than after the fold.
            if self.isCommandBarPresented {
                self.window?.contentView?.layoutSubtreeIfNeeded()
                self.commandBar?.reposition()
            }
        }
        foldHost.onWillMove = { [weak self] in
            self?.sidebar.suspendContentUpdates()
            self?.revealWindowButtonsForFold()
        }
        foldHost.onWillCrossFade = { [weak self] in
            guard let self else { return }
            // The card's near edge moves at once with the room: cross-fade it.
            Motion.crossFadeContents(of: self.pageColumn.view, duration: Motion.reduced)
        }
        foldHost.onWillHide = { [weak self] in
            // A departing sidebar never keeps keyboard focus.
            guard let self, let window = self.window,
                  let responder = window.firstResponder as? NSView,
                  responder.isDescendant(of: self.sidebar.view) else { return }
            window.makeFirstResponder(self.session.webView ?? self.pageHost.view)
        }
        foldHost.onSettled = { [weak self] target in self?.sidebarSettled(target) }
    }

    /// Commits the split's reservation at once. An animated fold calls it at the start of a
    /// Hide and at the end of a Show, with the card's near edge held where it is drawn.
    private func commitSidebarReservation(_ open: Bool) {
        guard let split = splitController, let item = sidebarItem else { return }
        applyingWidth = true
        defer { applyingWidth = false }
        pendingSidebarWidth = nil
        // The card's near edge changes with the room, before the split lays the page out:
        // otherwise the page sees the room's width and then the inset's (two resizes).
        applyCardInsets(reserved: open)
        let target = sidebarExpandedWidth
        if !open { setSidebarThickness(of: item, in: split, minimum: target, maximum: target) }
        if item.isCollapsed == open { item.isCollapsed = !open }
        split.hidesDivider = !open
        split.view.layoutSubtreeIfNeeded()
        if open { holdSidebar(at: target, split: split, item: item) }
        lockSidebarThickness()
    }

    private func sidebarSettled(_ target: SidebarFoldHost.Target) {
        guard !closed else { return }
        sidebar.setSpaceSwipeEnabled(target.visible)
        persistSidebarWidth()
        browserToolbar?.positionWindowButtons()
        commandBar?.reposition()
        if let model = pendingSidebarModel {
            pendingSidebarModel = nil
            presentSidebar(model, refreshToolbar: !chromeRefreshDeferred && !commandRefreshDeferred)
        }
        // One suspension spans a fold and its reversals; only the settle releases it.
        sidebar.resumeContentUpdates()
        // Shown again, from hidden or a peek: the current row is in view (`mac-tab-selection` D2).
        if target.visible, !sidebarWasShown { sidebar.revealOnShow() }
        sidebarWasShown = target.visible
        if chromeRefreshDeferred {
            chromeRefreshDeferred = false
            commandRefreshDeferred = false
            applyChrome()
        } else if commandRefreshDeferred {
            commandRefreshDeferred = false
            refreshCommandAvailability()
        }
        scheduleChromeLayout()
    }

    /// Writes the pair in the only conflict-free order: raising means the cap opens before
    /// the floor rises; shrinking below today's floor drops the floor first.
    private func setSidebarThickness(of item: NSSplitViewItem, in split: BrowserSplitViewController, minimum: CGFloat, maximum: CGFloat) {
        if item.maximumThickness < minimum {
            item.maximumThickness = maximum
            item.minimumThickness = minimum
        } else {
            item.minimumThickness = minimum
            item.maximumThickness = maximum
        }
        split.thicknessLimits = minimum...maximum
    }

    private func holdSidebar(at target: CGFloat, split: BrowserSplitViewController, item: NSSplitViewItem) {
        let target = SidebarWidthPolicy.clamp(target, windowWidth: window?.frame.width)
        adoptingWidth = true
        defer { adoptingWidth = false }
        setSidebarThickness(of: item, in: split, minimum: target, maximum: target)
        if split.splitView.bounds.width > 1 {
            split.splitView.setPosition(sidebarTrailing ? split.splitView.bounds.width - split.splitView.dividerThickness - target : target, ofDividerAt: 0)
            split.splitView.layoutSubtreeIfNeeded()
        }
        guard sidebarShows(width: target) else {
            pendingSidebarWidth = target
            return
        }
        pendingSidebarWidth = nil
        lockSidebarThickness()
        if !sidebarShows(width: target), split.splitView.bounds.width > 1 {
            split.splitView.setPosition(sidebarTrailing ? split.splitView.bounds.width - split.splitView.dividerThickness - target : target, ofDividerAt: 0)
            split.splitView.layoutSubtreeIfNeeded()
        }
    }

    /// Never mutates the split from inside a layout pass: an off-target divider is only
    /// recorded, and the settle runs one turn later, coalesced. A window too narrow to
    /// hold the sidebar beside the card settles as-is, and teardown stays inert.
    private var widthSettleScheduled = false
    private var widthSettleGeneration = 0

    private func scheduleSidebarWidthSettle() {
        guard compactInput != nil, foldTarget == .docked, foldHost?.target == .docked, foldHost?.reserved == true else { return }
        guard !closed, !sidebarMotionActive, !widthSettleScheduled, !dividerDragActive,
              let split = splitController else { return }
        guard !split.splitView.inLiveResize else { return }
        let target = pendingSidebarWidth ?? sidebarExpandedWidth
        guard pendingSidebarWidth != nil || !sidebarShows(width: target) else { return }
        guard canSettleSidebar(at: target, in: split) else { return }
        widthSettleGeneration += 1
        let generation = widthSettleGeneration
        widthSettleScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.widthSettleScheduled = false
            guard !self.closed, !self.sidebarMotionActive, !self.dividerDragActive,
                  self.widthSettleGeneration == generation, self.foldTarget == .docked else { return }
            guard self.pendingSidebarWidth != nil
                || !self.sidebarShows(width: self.sidebarExpandedWidth) else { return }
            self.applySidebarPresentation(animated: false)
        }
    }

    /// True when the split can place the sidebar at `target` beside the card minimum.
    private func canSettleSidebar(at target: CGFloat, in split: BrowserSplitViewController) -> Bool {
        guard split.splitView.bounds.width > 1 else { return false }
        let contentMinimum = split.splitViewItems.filter { $0.viewController !== reservation }.map(\.minimumThickness).reduce(0, +)
        let divider = split.splitView.dividerThickness
        return target + contentMinimum + divider <= split.splitView.bounds.width + 0.5
    }

    private func sidebarShows(width target: CGFloat) -> Bool {
        guard let view = sidebarItem?.viewController.view else { return false }
        return view.bounds.width > 1 && abs(view.bounds.width - target) < 1
    }

    /// A collapsed reservation keeps the width it reopens at; an open one takes divider drags.
    private func lockSidebarThickness() {
        guard let split = splitController, let item = sidebarItem else { return }
        if item.isCollapsed {
            let thickness = sidebarExpandedWidth
            setSidebarThickness(of: item, in: split, minimum: thickness, maximum: thickness)
            split.hidesDivider = true
        } else {
            setSidebarThickness(
                of: item,
                in: split,
                minimum: SidebarWidthPolicy.minimumExpanded,
                maximum: SidebarWidthPolicy.clamp(SidebarWidthPolicy.maximumExpanded, windowWidth: window?.frame.width)
            )
            split.hidesDivider = false
        }
    }

    private func installWidthTracking() {
        guard splitResizeObserver == nil, let split = splitController else { return }
        splitResizeObserver = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification,
            object: split.splitView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.noteSplitResized()
            }
        }
    }

    private func stopWidthTracking() {
        if let splitResizeObserver {
            NotificationCenter.default.removeObserver(splitResizeObserver)
            self.splitResizeObserver = nil
        }
    }

    /// Live-divider-drag bookkeeping: persist on each drag frame and once more when the
    /// drag ends, so the policy always holds the width the user chose — and the deferred
    /// settle then targets that width instead of fighting it.
    private var dividerDragActive = false

    private func noteSplitResized(ended: Bool = false) {
        // The overlay's width follows the reservation, including each divider-drag frame.
        foldHost?.layoutOverlay()
        guard !sidebarMotionActive else { return }
        commandBar?.reposition()
        guard compactInput != nil, !compactMode.isCompact, !closed else { return }
        guard let split = splitController else { return }
        let dragging = !ended && split.splitView.inLiveResize
        if dragging { dividerDragActive = true }
        let justDropped = ended || (!dragging && dividerDragActive)
        if justDropped { dividerDragActive = false }
        guard dragging || justDropped else { return }
        guard !sidebarPolicy.isCollapsed,
              let view = sidebarItem?.viewController.view,
              view.bounds.width > 1 else { return }
        let next = sidebarPolicy.resized(to: view.bounds.width)
        guard next != sidebarPolicy else { return }
        sidebarPolicy = next
        persistSidebarWidth()
    }

    private func rowTitle(_ session: BrowserSession) -> String {
        let title = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty, title != "Rain" { return title }
        if let url = session.committedURL {
            let host = AddressResolver.hostForDisplay(url)
            if !host.isEmpty { return host }
        }
        return "New Tab"
    }

    /// Launch focus sits on the page card until a real page replaces the start page.
    /// Hand it to the web view then — but only while the card, or nothing, still owns
    /// focus. A focus the user moved (the bar, find, a row) is never overridden.
    private func handLaunchFocusToPage() {
        guard !closed, let window, session.showingPage, session.failedLoad == nil, let webView = session.webView else { return }
        if let responder = window.firstResponder,
           responder !== window,
           responder !== window.contentView,
           responder !== page.view && responder !== pageHost.view { return }
        guard webView.window === window, webView.acceptsFirstResponder else { return }
        window.makeFirstResponder(webView)
    }

    /// Diagnostics: the last spinner progress this window's sidebar recorded for a tab.
    func sidebarLastReportedProgress(for tabID: UUID) -> Double? {
        sidebar.lastReportedProgress(for: tabID)
    }

    /// Progress of any tab this window's sidebar shows, selected or background. The card's
    /// 2 pt line stays with the bound session; only rows and essentials consume this.
    func noteSidebarProgress(_ progress: Double, tabID: UUID) {
        guard !closed else { return }
        sidebar.noteProgress(progress, tabID: tabID)
    }

    func applyCommandBarAppearance(_ appearance: NSAppearance) {
        commandBar?.applyAppearance(appearance)
    }

    var isCommandBarPresented: Bool { commandBar?.isPresented == true }
    /// What was typed: while a completion shows, the field also holds its selected rest.
    var commandBarQuery: String { performingQuery ?? inlineCompletion?.typed ?? browserToolbar.addressView.query }
    /// What was typed when a row was chosen: the panel closes and editing ends before the row
    /// opens, a moment later, and the address field learns from this text (D5, D7).
    private var performingQuery: String?
    /// Set while Rain writes the completion into the field, so its own selection isn't taken
    /// as the person accepting it.
    private var applyingCompletion = false
    /// The completion the field shows (`mac-address-suggestions` D7), and the last typed text,
    /// to tell a deletion (no completion until the next character) from typing.
    private var inlineCompletion: (typed: String, text: String, url: URL)?
    private var lastTypedQuery = ""
    private var completionPaused = false
    var commandBarRows: [CommandBarRow] { commandBar?.displayedRows ?? [] }
    var commandBarFrame: NSRect? { commandBar?.window?.frame }
    /// The suggestions panel is a separate child window; captures need its number too.
    var commandBarWindow: NSWindow? { commandBar?.window }
    var commandBarSelection: Int? { commandBar?.selectionIndex }
    var startPageIsPrivate: Bool { startPage.isPrivate }
    var startPageSuggestions: [StartPageFavorite] { startPage.suggestions }
    var startPageFavorites: [StartPageFavorite] { startPage.favorites }
    var startPageReading: [StartPageReadingItem] { startPage.reading }
    var startPagePlaylist: [PlaylistItem] { startPage.playlist }

    func testingSetCommandBarQuery(_ text: String) {
        commandBar?.testingSetQuery(text)
    }

    func testingActivateCommandBar(newTab: Bool) {
        commandBar?.testingActivate(newTab: newTab)
    }

    func testingMoveCommandBarSelection(by delta: Int) {
        commandBar?.testingMoveSelection(by: delta)
    }

    func testingChooseCommandBar(id: String, newTab: Bool) {
        commandBar?.testingChoose(id: id, newTab: newTab)
    }

    func testingCommandBarClickOutside() {
        commandBar?.testingClickOutside()
    }

    func testingOfferPersonalStartPage(_ content: StartPageContent) {
        startPage.show(content)
    }

    func testingPlayStartPage(_ item: PlaylistItem) {
        startPage.play(item)
    }

    var commandBarFieldIsFocused: Bool {
        guard let field = browserToolbar?.addressView.field else { return false }
        if window?.firstResponder === field { return true }
        guard let editor = window?.firstResponder as? NSTextView else { return false }
        return editor.delegate as AnyObject === field
    }

    var printableWebView: WKWebView? {
        guard canSharePage, session.showingPage, session.protectionError == nil,
              !session.pageCrashed, !session.presentsUnloadedSpace,
              session.runtime?.hasCommittedWebPage == true else { return nil }
        if session.readerAvailability.isShowing {
            return ReaderPresenter.shared.readerWebView(for: session.id)
        }
        return session.webView
    }

    static func createPagePDF(from webView: WKWebView, completion: @escaping @MainActor @Sendable (Result<Data, Error>) -> Void) {
        webView.createPDF(configuration: WKPDFConfiguration(), completionHandler: completion)
    }

    static func createPageWebArchive(from webView: WKWebView, completion: @escaping @MainActor @Sendable (Result<Data, Error>) -> Void) {
        webView.createWebArchiveData(completionHandler: completion)
    }

    @objc func savePageAs(_ sender: Any?) {
        guard printableWebView != nil, let webView = session.webView, let window else { return }
        let filename = String(Self.suggestedPDFFilename(for: webView.title ?? session.title).dropLast(4)) + ".webarchive"
        Self.createPageWebArchive(from: webView) { result in
            switch result {
            case .failure(let error):
                NSAlert(error: error).beginSheetModal(for: window)
            case .success(let data):
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.webArchive]
                panel.nameFieldStringValue = filename
                panel.beginSheetModal(for: window) { response in
                    guard response == .OK, let url = panel.url else { return }
                    do { try data.write(to: url, options: .atomic) }
                    catch { NSAlert(error: error).beginSheetModal(for: window) }
                }
            }
        }
    }

    @objc func reloadPageIgnoringCache(_ sender: Any?) {
        guard !closed, canInteract?() != false, session.canReload else { return }
        session.reload(ignoringCache: true)
    }

    static func suggestedPDFFilename(for title: String) -> String {
        let forbidden = CharacterSet.controlCharacters
            .union(.newlines)
            .union(CharacterSet(charactersIn: "/:"))
        let cleaned = String(title.unicodeScalars.filter { !forbidden.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var stem = ""
        var length = 0
        for scalar in cleaned.unicodeScalars {
            let count = scalar.utf16.count
            guard length + count <= 200 else { break }
            stem.unicodeScalars.append(scalar)
            length += count
        }
        return (stem.isEmpty ? "Untitled" : stem) + ".pdf"
    }

    @objc func exportPagePDF(_ sender: Any?) {
        guard let webView = printableWebView, let window else { return }
        let filename = Self.suggestedPDFFilename(for: webView.title ?? session.title)
        Self.createPagePDF(from: webView) { result in
            switch result {
            case .failure(let error):
                NSAlert(error: error).beginSheetModal(for: window)
            case .success(let data):
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.pdf]
                panel.nameFieldStringValue = filename
                panel.beginSheetModal(for: window) { response in
                    guard response == .OK, let url = panel.url else { return }
                    do {
                        try data.write(to: url, options: .atomic)
                    } catch {
                        NSAlert(error: error).beginSheetModal(for: window)
                    }
                }
            }
        }
    }

    var canSharePage: Bool {
        canInteract?() != false && !closed && session.committedURL.map(SessionTab.isCommittedWebURL) == true
    }
    @objc func sharePage(_ sender: Any?) {
        guard canSharePage, let url = session.committedURL else { return }
        let picker = NSSharingServicePicker(items: [url])
        // The field when it shows, else the active pane's top-trailing corner (D3).
        let view = addressAnchor
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
    /// ⌘S, View ▸ Show/Hide Sidebar and the toolbar toggle. A docked sidebar hides; a hidden one comes back docked, and so does a
    /// compact sidebar, hidden or peeking (⌘S pins a peek, leaving compact mode).
    @objc func toggleSidebar(_ sender: Any?) {
        guard !closed, canInteract?() != false else { return }
        if !compactMode.isCompact { toggleSidebarCollapsed(); return }
        if sidebarPolicy.isCollapsed {
            sidebarPolicy = sidebarPolicy.expanded()
            compactMode.setSidebarHidden(false)
        }
        toggleCompactMode(sender)
    }

    @objc func toggleCompactMode(_ sender: Any?) {
        cancelSpaceSwipe()
        guard !closed, canInteract?() != false else { return }
        compactMode.toggleCompact()
        if let windowID, !session.isPrivate {
            sidebarWidths.saveCompact(compactMode.isCompact, for: windowID)
        }
    }

    private func restoreCompactMode() {
        let desired = !session.isPrivate && windowID.map { sidebarWidths.isCompact(for: $0) } == true
        compactMode.setSidebarHidden(sidebarPolicy.isCollapsed)
        if desired != compactMode.isCompact { compactMode.toggleCompact() }
    }

    private func applySidebarSide() {
        guard !closed, let split = splitController, let foldHost, compactInput != nil else { return }
        Motion.crossFadeContents(of: window?.contentView ?? split.view, duration: Motion.crossFades(split.view) ? Motion.reduced : Motion.crossFade)
        // Changing sides settles a fold first; the reservation then moves to the other end.
        foldHost.settleNow()
        compactInput.side = sidebarTrailing ? .trailing : .leading
        foldHost.side = sidebarTrailing ? .trailing : .leading
        split.sidebarTrailing = sidebarTrailing
        if let item = sidebarItem {
            let index = sidebarTrailing ? split.splitViewItems.count - 1 : 0
            if split.splitViewItems.firstIndex(where: { $0 === item }) != index {
                applyingWidth = true
                split.removeSplitViewItem(item)
                split.insertSplitViewItem(item, at: sidebarTrailing ? split.splitViewItems.count : 0)
                applyingWidth = false
            }
        }
        applySidebarPresentation(animated: false)
        browserToolbar?.refresh()
        scheduleChromeLayout()
    }
    @objc func showTabs(_ sender: Any?) {
        guard !closed, canInteract?() != false, window?.attachedSheet == nil else { return }
        foldHost?.settleNow()
        cancelSpaceSwipe()
        dismissLibrary()
        if tabOverview.isPresented { tabOverview.dismiss(); return }
        page.dismissFind()
        if linkPreview.session != nil { linkPreview.dismiss() }
        browserToolbar.addressView.endEditing()
        closeCommandBar()
        refreshTabOverview()
        tabOverview.present(over: pageHost.view)
        tabOverview.snapshots.capture(session)
    }

    /// Tab search remains a command-bar action, separate from the visual overview.
    @objc func searchTabs(_ sender: Any?) {
        foldHost?.settleNow()
        tabOverview.dismiss()
        guard !closed, canInteract?() != false, let window, window.attachedSheet == nil else { return }
        page.dismissFind()
        if linkPreview.session != nil { linkPreview.dismiss() }
        closeCommandBar()
        if addressRests, !commandBarQuery.isEmpty { session.addressDraft = commandBarQuery }
        commandBarMode = .tabs
        let bar = ensureCommandBar()
        raiseAddress()
        browserToolbar.addressView.focusAddress(text: "", selectAll: false)
        bar.present(in: window, text: "", selectAll: false)
        refreshCommandBar(query: "", mode: .tabs)
    }

    private func installTabOverview() {
        (window as? SplitAwareWindow)?.onOverviewKeyDown = { [weak self] event in
            if let controller = self?.libraryController, event.keyCode == 53 {
                controller.escape()
                return true
            }
            if let controller = self?.libraryController, controller.handleActivityKey(event) { return true }
            if self?.tabOverview.handleKey(event) == true { return true }
            if self?.routeCertificateWarningKey(event) == true { return true }
            if self?.routeNewTabPageKey(event) == true { return true }
            return event.type == .keyDown && self?.routeTypingToRestingField(event) == true
        }
        tabOverview.onPresentationChange = { [weak self] presented in
            self?.overviewShown = presented
            self?.placeToast()
            self?.updatePaneCards()
            self?.pageHost.activationSuspended = presented || self?.libraryController != nil
            self?.linkPreview.inputMonitoringSuspended = presented
            self?.compactInput.pointerMonitoringSuspended = presented && self?.compactMode.state != .peeking
        }
        tabOverview.canInteract = { [weak self] in self.map { !$0.closed && $0.canInteract?() != false } ?? false }
        tabOverview.favicon = { [weak self] item in self?.sidebar.overviewFavicon(for: item) }
        tabOverview.pageBackground = { [weak self] id in
            guard let self, let session = self.linkWorkspace?.sessionForTabID(id) else { return nil }
            // A start or error page is native: its ground is the card's, never the blank web view's.
            guard TabOverviewSnapshotStore.showsWebContent(session) else {
                let dark = self.window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                return ChromeTokens.Arc.pageGround(dark: dark)
            }
            // The page's own ground, not its theme color: a site may declare a white
            // theme color over a dark page, which showed as white edges in the zoom.
            guard let color = session.webView?.underPageBackgroundColor else { return nil }
            return color.alphaComponent > 0 ? color : nil
        }
        tabOverview.startPagePicture = { [weak self] id, showsField, fresh in
            self?.overviewNewTabPicture(for: id, showsField: showsField, fresh: fresh)
        }
        tabOverview.showsStartPage = { [weak self] id in
            guard let session = self?.linkWorkspace?.sessionForTabID(id) else { return false }
            // A blank New Tab, in either style; a failure on an empty tab keeps its own card.
            return session.showsBlankNewTab
        }
        trackStartPagePicture()
        sidebar.onOverviewFaviconChange = { [weak self] in
            guard let self, self.tabOverview.isPresented else { return }
            self.tabOverview.refreshImages()
        }
        tabOverview.onChoose = { [weak self] id in
            guard let self else { return }
            if self.sidebarModel.essentials.contains(where: { $0.id == id }) { self.onSelectEssential?(id) }
            else { self.onSelectTab?(id) }
        }
        tabOverview.onClose = { [weak self] id in self?.onCloseTab?(id) }
        // Every close in Tab Overview can be undone from the window's toast (`mac-tab-selection`
        // D6). A pinned tile's close unloads it, as its × always did.
        tabOverview.onCloseTabs = { [weak self] ids in
            guard let self, let workspace = self.linkWorkspace else { return }
            let tiles = Set(self.sidebarModel.essentials.map(\.id))
            ids.filter(tiles.contains).forEach { self.onCloseTab?($0) }
            let rows = ids.filter { !tiles.contains($0) }
            guard !rows.isEmpty else { return }
            do {
                // A close made while the toast still offers a batch joins it: one Restore.
                if let batch = try workspace.closeTabsUndoably(rows, in: self, joining: self.toastBatchID) {
                    self.presentClosedBatch(batch)
                }
            } catch { workspace.onFailure?(error) }
        }
        tabOverview.onUndo = { [weak self] in self?.restoreFromToast() ?? false }
        tabOverview.onBarChange = { [weak self] in self?.placeToast() }
        // Selected tabs go to a new session or another one (mac-sessions D3, mac-tab-selection D7).
        // The sidebar's own list of sessions: cheap enough to read on every selection change.
        tabOverview.sessionChoices = { [weak self] in
            guard let self, !self.sidebarModel.isPrivate else { return [] }
            return self.sidebarModel.spaces.map {
                TabOverviewActionBar.SessionChoice(key: $0.id, name: $0.name, symbol: $0.symbol, isCurrent: $0.isCurrent)
            }
        }
        tabOverview.canSelect = { [weak self] id in
            guard let self else { return false }
            return self.splitCatalog?.commandState(for: id).map { $0.role != .essential } ?? false
        }
        tabOverview.canMove = { [weak self] id in
            guard let self, !self.session.isPrivate else { return false }
            return self.splitCatalog?.commandState(for: id).map { $0.role != .essential } ?? false
        }
        // Split from the overview: a drop, Split View, a card's actions (`mac-tab-overview`).
        tabOverview.canSplit = { [weak self] ids in self?.canSplitTabs(ids) ?? false }
        tabOverview.onSplit = { [weak self] ids, layout, active in
            guard let self, !self.closed, self.canInteract?() != false, let split = self.onOverviewSplit else { return false }
            self.foldHost?.settleNow()
            return split(ids, layout, active)
        }
        tabOverview.restingPaneFrame = { [weak self] in self?.pageHost.activePaneFrameInWindow }
        tabOverview.pageAreaSize = { [weak self] in self?.pageHost.layoutBounds.size }
        tabOverview.onNewSession = { [weak self] name, ids in
            guard let self, let workspace = self.linkWorkspace else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    if try await workspace.newSession(named: name, moving: ids, from: self) { self.tabOverview.dismiss() }
                } catch { workspace.onFailure?(error) }
            }
        }
        tabOverview.onMoveToSession = { [weak self] ids, key in
            guard let self, let workspace = self.linkWorkspace, key != self.spaceKey,
                  let target = self.sidebarModel.spaces.first(where: { $0.id == key }) else { return }
            do {
                // Tab Overview stays on this session; the toast offers the other one.
                let moved = try workspace.moveTabs(ids, to: key, showingIn: self, switching: false)
                guard moved > 0 else { return }
                self.toast.show(message: moved == 1 ? "Moved 1 tab to \(target.name)" : "Moved \(moved) tabs to \(target.name)",
                                action: "Show", key: nil, onAction: { [weak self, weak workspace] in
                    guard let self, let workspace, !self.closed else { return }
                    do { try workspace.show(space: key, in: self) } catch { workspace.onFailure?(error) }
                }, onEnd: { [weak self] in self?.tabOverview.toastShowing = false })
                self.toastBatchID = nil
                self.tabOverview.toastShowing = true
                self.placeToast()
            } catch { workspace.onFailure?(error) }
        }
        tabOverview.onNewTab = { [weak self] in
            guard let self else { return }
            self.dismissLibrary()
            self.onNewTab?(self)
        }
        pageHost.onOverviewPinch = { [weak self] event in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            if event.phase == .began {
                // The zoom starts from the page's final frame, never a translated one.
                self.foldHost?.settleNow()
                self.overviewMagnification = 0
                // Photograph the page as the fingers land, so even the first overview
                // zooms out of it instead of only fading in.
                if !self.tabOverview.isPresented { self.tabOverview.snapshots.capture(self.session) }
            }
            if event.phase == .began {
                self.pinchFeedback.reset()
                // The pane under the fingers is the one a pinch out zooms.
                self.pinchPane = self.splitPaneFrames.first { $0.value.contains(
                    self.pageHost.layoutContentPoint(fromWindow: event.locationInWindow)) }?.key
            }
            self.overviewMagnification += event.magnification
            let outcome = self.pinchOutcome(for: self.overviewMagnification)
            if event.phase == .began || event.phase == .changed, self.pinchFeedback.update(outcome) {
                TrackpadFeedback.play(.threshold)
            }
            if event.phase == .ended {
                self.overviewMagnification = 0
                self.pinchFeedback.reset()
                self.performPinch(outcome)
            } else if event.phase == .cancelled { self.overviewMagnification = 0; self.pinchFeedback.reset() }
        }
        // WKWebView normally consumes magnification. Route page-column gestures
        // through the container's public responder hook before WebKit sees them.
        overviewGestureMonitor = NSEvent.addLocalMonitorForEvents(matching: .magnify) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return event }
                // Classify against settled geometry: a fold in flight ends before the pinch.
                if event.phase == .began || event.phase == .mayBegin { self.foldHost?.settleNow() }
                guard self.pageHost.view.bounds.contains(self.pageHost.view.convert(event.locationInWindow, from: nil)) else { return event }
                self.pageHost.view.magnify(with: event)
                return nil
            }
        }
        // The page under Tab Overview hears mouse moves through its own tracking area, which
        // doesn't care what covers it, and set its cursor from what lay beneath: an I-beam over
        // the page's text in Tab Overview's empty corner. Nothing in Tab
        // Overview uses mouse moves (its hovers are enter and exit), so they stop here.
        overviewPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.window, self.tabOverview.isPresented else { return event }
                let overview = self.tabOverview.view
                guard overview.bounds.contains(overview.convert(event.locationInWindow, from: nil)) else { return event }
                return nil
            }
        }
    }

    // MARK: Toast (`mac-tab-selection` D6)

    /// "Closed 12 tabs · Restore ⇧⌘T" for tabs this window closed together. Restore puts them
    /// back; in Tab Overview the restored cards come back selected. A private window's batch is
    /// forgotten when the toast leaves.
    func presentClosedBatch(_ batch: ClosedTabBatch) {
        guard !closed else { return }
        let title = batch.tabs.first?.entry.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message: String
        if batch.count == 1, !title.isEmpty {
            let cut = title.count > 32 ? String(title.prefix(31)) + "…" : title
            message = "Closed “\(cut)”"
        } else {
            message = batch.count == 1 ? "Closed 1 tab" : "Closed \(batch.count) tabs"
        }
        let id = batch.id
        let isPrivate = batch.isPrivate
        // The toast keeps only the batch's id and asks the workspace for it, so a privacy purge
        // that drops the batch leaves nothing to restore. A private window has no ⇧⌘T.
        toast.show(message: message, action: "Restore", key: isPrivate ? nil : "⇧⌘T", onAction: { [weak self] in
            self?.restoreClosedBatch(id)
        }, onEnd: { [weak self] in
            if self?.toastBatchID == id { self?.toastBatchID = nil }
            self?.tabOverview.toastShowing = false
            if isPrivate { self?.linkWorkspace?.forgetClosedBatch(id) }
        })
        toastBatchID = id
        tabOverview.toastShowing = true
        placeToast()
    }

    /// The batch the toast offers to restore.
    private(set) var toastBatchID: UUID?
    /// The sidebar showed when the fold last settled: only a hidden one coming back reveals.
    private var sidebarWasShown = true

    /// The batch the toast offers is gone (restored by ⇧⌘T, purged, or no longer the newest
    /// close): the toast leaves, unless by then it offers another (a close that joined it).
    func closedBatchGone(_ id: UUID) {
        guard toastBatchID == id else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.toastBatchID == id else { return }
            self.toast.dismiss()
        }
    }

    private func restoreClosedBatch(_ id: UUID) {
        guard !closed, let workspace = linkWorkspace else { return }
        do {
            guard let restored = try workspace.restoreClosedBatch(id) else { NSSound.beep(); return }
            if tabOverview.isPresented { tabOverview.selectRestored(Array(restored.values)) }
        } catch { workspace.onFailure?(error) }
    }

    /// ⌘Z in Tab Overview: the toast's Restore, while it offers one.
    @discardableResult
    func restoreFromToast() -> Bool {
        guard toast.isShown, toastBatchID != nil else { return false }
        toast.performAction()
        return true
    }

    /// The toast's width, and its place: above Tab Overview's bar while that shows.
    func placeToast() {
        guard toast.isShown else { return }
        toastWidth?.constant = toast.preferredWidth
        let clearance = tabOverview.isPresented ? tabOverview.barClearance : 20
        toastBottom?.constant = -(ChromeTokens.Arc.cardFrame + max(20, clearance))
    }

    private func refreshTabOverview() {
        let rows = sidebarModel.pinned + sidebarModel.normal
        var seen = Set<UUID>()
        // Profile-wide tiles retain their grid order, including unloaded tiles.
        var items: [SidebarModel.Item] = sidebarModel.isPrivate ? [] : sidebarModel.essentials
        var splits: [UUID: (split: Session2Split, panes: [SidebarModel.Item])] = [:]
        let models = sidebarModel.isPrivate ? [] : spaceKey.flatMap { splitCatalog?.space($0)?.splits } ?? []
        for row in rows {
            guard !seen.contains(row.id) else { continue }
            if let group = sidebarModel.splits.first(where: { $0.contains(row.id) }) {
                seen.formUnion(group)
                // The active pane represents its split; inactive groups use their
                // first pane in sidebar order until the owner activates that group.
                let shown = rows.first { group.contains($0.id) && $0.isSelected } ?? row
                items.append(shown)
                // Its card shows every pane at its share (`mac-tab-overview`).
                if let model = models.first(where: { $0.tabIDs.contains(shown.id) }) {
                    let panes = model.tabIDs.compactMap { id in rows.first { $0.id == id } }
                    if panes.count == model.tabIDs.count { splits[shown.id] = (model, panes) }
                }
            } else { seen.insert(row.id); items.append(row) }
        }
        for id in tabOverview.snapshots.tabIDs {
            let live = linkWorkspace?.sessionForTabID(id)
            if live == nil || live?.runtime == nil { tabOverview.snapshots.remove(id) }
        }
        tabOverview.update(items: items, pinnedCount: sidebarModel.isPrivate ? 0 : sidebarModel.essentials.count,
                           spaceTitle: sidebarModel.spaceName, splits: splits)
    }

    private func shutdownTabOverview() {
        if let overviewGestureMonitor { NSEvent.removeMonitor(overviewGestureMonitor) }
        overviewGestureMonitor = nil
        if let overviewPointerMonitor { NSEvent.removeMonitor(overviewPointerMonitor) }
        overviewPointerMonitor = nil
        pageHost.onOverviewPinch = nil
        sidebar.onOverviewFaviconChange = nil
        startPagePictures.removeAll()
        closeServersPopover()
        tabOverview.shutdown()
        pageHost.activationSuspended = false
        linkPreview.inputMonitoringSuspended = false
        compactInput.pointerMonitoringSuspended = false
    }

    private func wireToolbar() {
        let address = browserToolbar.addressView
        address.shieldsButton.target = self
        address.shieldsButton.action = #selector(showShieldsForThisSite(_:))
        address.onLayout = { [weak self] in
            guard let self, !self.sidebarMotionActive else { return }
            self.commandBar?.reposition()
        }
        address.onEndEditing = { [weak self] in
            // Leaving the field puts back what was typed; Return or a chosen row opened the
            // completion already (D7).
            if let self, let completion = self.inlineCompletion {
                self.inlineCompletion = nil
                self.browserToolbar.addressView.setQuery(completion.typed)
            }
            self?.closeCommandBar()
            // Focus left the field: a click on the sidebar, another window's sheet. A raised
            // field goes away unless focus moved to its own controls.
            DispatchQueue.main.async { [weak self] in self?.putAwayAfterFocusLoss() }
        }
        address.onExplicitEnd = { [weak self] in
            guard let self, !self.closed else { return }
            self.addressRaised = false
            self.updateAddressPresentation()
        }
        address.onQueryChange = { [weak self] text in self?.addressQueryChanged(text) }
        address.field.onDropText = { [weak self] text in self?.navigateDroppedAddress(text) ?? false }
        address.onCommand = { [weak self] selector, key in self?.handleAddressCommand(selector, key: key) ?? false }
    }

    private func addressQueryChanged(_ text: String) {
        guard !closed, canInteract?() != false, let window, window.attachedSheet == nil else { return }
        // The New Tab page dims and lights what matches while the docked field holds text (D3).
        if addressOverlay?.presentation == .docked { startPage.query = text; startPage.focused = nil }
        // The panel repeating the typed text while the field still shows its completion
        // changes nothing (D7).
        if let completion = inlineCompletion, text == completion.typed,
           browserToolbar.addressView.field.currentEditor()?.string == completion.text {
            return
        }
        // Otherwise the person edited: a completion shown is gone or typed over. Removing it,
        // or shortening the text, pauses completion until the next character, so Delete
        // takes it away; the same text again keeps the state.
        if inlineCompletion?.typed == text || (text.count < lastTypedQuery.count && lastTypedQuery.hasPrefix(text)) {
            completionPaused = true
        } else if text != lastTypedQuery {
            // More than one character at once (a paste) doesn't complete either.
            completionPaused = text.count > lastTypedQuery.count + 1
        }
        lastTypedQuery = text
        inlineCompletion = nil
        if commandBarMode == .suggestions, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            closeCommandBar()
            return
        }
        let bar = ensureCommandBar()
        if !bar.isPresented {
            foldHost?.settleNow()
            bar.present(in: window, text: text, selectAll: false)
        }
        refreshCommandBar(query: text, mode: commandBarMode)
    }

    /// `key` is the key event that sent the command, if one did. Modifiers come from it and
    /// never from `NSApp.currentEvent`, which can be an older event with ⌘ held.
    private func handleAddressCommand(_ selector: Selector, key: NSEvent? = nil) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)):
            commandBar?.moveSelection(by: -1)
        case #selector(NSResponder.moveDown(_:)):
            if enterNewTabPageFocus() { return true }
            commandBar?.moveSelection(by: 1)
        case #selector(NSResponder.insertTab(_:)):
            return enterNewTabPageFocus()
        case #selector(NSResponder.cancelOperation(_:)):
            // Escape takes a completion away first, then closes the suggestions. Then a raised
            // field goes away and the page takes focus; a New Tab's resting field clears its
            // draft and stays.
            if let completion = inlineCompletion, let editor = browserToolbar.addressView.field.currentEditor() {
                inlineCompletion = nil
                completionPaused = true
                applyingCompletion = true
                defer { applyingCompletion = false }
                editor.string = completion.typed
                editor.selectedRange = NSRange(location: (completion.typed as NSString).length, length: 0)
                applyRanked(completion.typed)
                return true
            }
            if isCommandBarPresented { closeCommandBar(); return true }
            if addressOverlay?.presentation.isRestingOnNewTab == true {
                // On the New Tab page (`mac-new-tab-page` D4): clear the field, then leave edit
                // mode, then leave the player.
                if browserToolbar.addressView.query.isEmpty, startPage.editing {
                    startPage.editing = false
                    return true
                }
                if browserToolbar.addressView.query.isEmpty, startPage.playingItem != nil {
                    startPage.stopPlayingHere()
                    return true
                }
                browserToolbar.addressView.setQuery("")
                session.addressDraft = nil
                startPage.query = ""
                return true
            }
            putAwayAddress(focusPage: true)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            let flags = key?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? []
            let newTab = selector == #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) || flags.contains(.command)
            if commandBarMode == .tabs {
                // A Tabs query only selects a tab; an unmatched query stays editable.
                commandBar?.performSelection(newTab: newTab)
                return true
            } else if flags.contains(.command), openAddressInPane(floating: flags.contains(.option)) {
                return true
            } else if isCommandBarPresented, !commandBarRows.isEmpty {
                commandBar?.performSelection(newTab: newTab)
            } else if let address = CommandBarModel.address(for: browserToolbar.addressView.query, engine: .current) {
                performCommandBar(.address(address), newTab: newTab)
            }
            session.addressDraft = nil
            browserToolbar.addressView.endEditing()
        default: return false
        }
        return true
    }

    /// ⌘Return opens the selected suggestion or the typed address in a new pane, ⌥⌘Return in
    /// the floating pane (mac-panes D2); in an empty field ⌘Return is New Pane. False leaves
    /// ⌘Return to the new-tab path: the window can't take another pane, or the selection has
    /// no address.
    private func openAddressInPane(floating: Bool) -> Bool {
        let content: BrowserWorkspace.PaneContent?
        let typed = browserToolbar.addressView.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty, !(isCommandBarPresented && !commandBarRows.isEmpty) {
            // The field New Pane and New Tab leave focused: ⌘Return again opens another pane.
            guard !floating, canAddPane, libraryController == nil else { return false }
            newSplit(nil)
            return true
        }
        if isCommandBarPresented, !commandBarRows.isEmpty {
            switch commandBar?.selectedRow {
            case let .address(address): content = .typed(address.url, visit: CommandBarModel.visitContext(for: .address(address), typed: commandBarQuery))
            case let .favorite(location), let .history(location): content = .committed(location.url)
            case let .tab(tab): content = tab.url.map { .committed($0) }
            default: content = nil
            }
        } else {
            content = CommandBarModel.address(for: browserToolbar.addressView.query, engine: .current).map {
                .typed($0.url, visit: CommandBarModel.visitContext(for: .address($0), typed: commandBarQuery))
            }
        }
        guard let content, let workspace = linkWorkspace else { return false }
        let url: URL
        switch content { case let .typed(typed, _): url = typed; case let .committed(committed): url = committed }
        let origin = session
        if floating {
            // The floating pane is the link preview, which loads committed web addresses only.
            guard url.user == nil, url.password == nil, SessionTab.isCommittedWebURL(url) else { return false }
            origin.addressDraft = nil
            browserToolbar.addressView.endEditing()
            openLinkPreview(url)
            return true
        }
        guard canAddPane else { return false }
        foldHost?.settleNow()
        // A refused pane keeps the typed text.
        guard workspace.openInPane(content, from: self) else { return false }
        origin.addressDraft = nil
        browserToolbar.addressView.endEditing()
        return true
    }

    private func wireStartPage() {
        startPage.followNewTabStyle()
        startPage.spaceTint = { [weak self] in SpaceTint.color(named: self?.sidebarModel.spaceColorName ?? "blue") }
        startPage.faviconForURL = { [weak self] url in self?.sidebar.startPageFavicon(for: url) }
        sidebar.onStartPageFaviconChange = { [weak self] in self?.startPage.faviconRevision &+= 1 }
        if let delegate = NSApp.delegate as? AppDelegate, case let .success(root) = delegate.supportDirectory() {
            startPage.configure(store: StartPageSettingsStore(root: root))
        }
        startPage.onOpenInNewTab = { [weak self] url in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.linkWorkspace?.openLinkInNewTab(url, from: self)
        }
        startPage.onLoadExtras = { [weak self] profileID in
            guard let self, !self.closed, !self.session.isPrivate, self.spaceKey?.profileID == profileID else { return ([], []) }
            let history = (try? await self.commandLibrary?.frequentHistory(limit: 48, profileID: profileID)) ?? []
            guard !self.closed, !self.session.isPrivate, let space = self.spaceKey, space.profileID == profileID else { return ([], []) }
            return (history, self.linkWorkspace?.recentlyClosed(in: space, limit: 5) ?? [])
        }
        startPage.onOpenURL = { [weak self] url in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.session.addressText = url.absoluteString
            self.submitAddress()
        }
        startPage.onShowAllReadingList = { [weak self] in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.showLibrary(.readingList)
        }
        startPage.onPlay = { [weak self] item in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            guard self.playlistShelfOwns(item) else { return }
            // On the New Tab page an item with a stream plays in place; one without opens its
            // page in this tab (`mac-new-tab-page` D9).
            if self.session.isEmptyNewTab, BrowserAppearanceSettings.shared.newTabStyle == .startPage {
                if item.streamURL != nil, let service = PlaylistPlaybackCenter.service {
                    self.session.startPagePlayingItem = item
                    self.startPage.playingItem = item
                    StartPagePlaybackOwner.shared.model = self.startPage
                    StartPagePlaybackOwner.shared.sessionID = self.session.id
                    // A mute from another tab's row doesn't carry over.
                    service.player.isMuted = false
                    service.play(item: item)
                    self.linkWorkspace?.refresh(self.session.id)
                    // The tab that played before loses its mark.
                    self.linkWorkspace?.controllers.forEach { $0.refreshTabMedia() }
                    self.trackStartPagePlayback(service)
                    return
                }
                if item.streamURL == nil, let page = item.pageURL {
                    self.startPage.open(page)
                    return
                }
            }
            if let play = CommandBarFeatures.playPlaylist {
                play(item)
            } else {
                PlaylistPlaybackCenter.service?.play(item: item)
            }
        }
        wireNewTabPage()
    }

    /// NULL and deleted origins play from Personal only. A living origin plays only in that profile.
    /// A failed lookup plays from nowhere. A closed Playlist library does not count every id as deleted.
    private func playlistShelfOwns(_ item: PlaylistItem) -> Bool {
        guard !session.isPrivate, let profileID = spaceKey?.profileID else { return false }
        return StartPageContent.owns(item, profileID: profileID, profilePresence: Self.playlistOriginPresence)
    }

    /// Queue closed: treat every id as living so another profile's rows stay off Personal.
    /// Queue open: a thrown query is `.unknown` and must not look like deletion.
    private static func playlistOriginPresence(_ id: UUID) -> PlaylistProfilePresence {
        guard PlaylistCenter.queue != nil else { return .exists }
        return PlaylistOriginStore.profilePresence(id)
    }

    /// The sidebar's playing mark follows the New Tab player's play and pause (D9), from the
    /// first play in this window on.
    private func trackStartPagePlayback(_ service: PlaybackService) {
        guard !closed, !startPagePlaybackTracked else { return }
        startPagePlaybackTracked = true
        withObservationTracking {
            _ = (service.isPrimaryPaused, service.current)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                self.startPagePlaybackTracked = false
                self.followStartPagePlayback(service)
                self.sidebar.refreshTabMedia()
                self.trackStartPagePlayback(service)
            }
        }
    }
    private var startPagePlaybackTracked = false

    /// The Playlist moved on (the next item at the end, or another item from the player window):
    /// the tab playing on its New Tab follows, since its player shows that playback (D9).
    private func followStartPagePlayback(_ service: PlaybackService) {
        let owner = StartPagePlaybackOwner.shared
        guard owner.owns(startPage), let id = owner.sessionID, let playing = linkWorkspace?.sessionForTabID(id),
              let held = playing.startPagePlayingItem, let next = service.sourceItem,
              service.current?.playlistItemID == next.id, next.id != held.id else { return }
        playing.startPagePlayingItem = next
        if startPage.activeSessionID == id, startPage.playingItem?.id == held.id { startPage.playingItem = next }
        linkWorkspace?.refresh(id)
    }

    /// The New Tab page's ways out (`mac-new-tab-page`): the Library, Reader, the tab already
    /// showing a server, and the control room's sources.
    private func wireNewTabPage() {
        startPage.onStopPlaying = { [weak self] in
            guard let self, self.session.startPagePlayingItem != nil else { return }
            self.session.startPagePlayingItem = nil
            // The row's mute was for this tab's playing only.
            if StartPagePlaybackOwner.shared.sessionID == self.session.id { PlaylistPlaybackCenter.service?.player.isMuted = false }
            self.linkWorkspace?.refresh(self.session.id)
        }
        startPage.onShowLibrary = { [weak self] section in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.showLibrary(section)
        }
        startPage.onShowPlaylist = { NSApp.sendAction(#selector(AppDelegate.showPlaylist(_:)), to: nil, from: nil) }
        startPage.onOpenReader = { [weak self] url in
            guard let self, !self.closed, self.canInteract?() != false else { return }
            self.session.opensReaderWhenReady = true
            self.session.addressText = url.absoluteString
            self.submitAddress()
        }
        startPage.tabShowingOrigin = { [weak self] url in self?.newTabPageTab(showing: url)?.id }
        startPage.onSwitchToTab = { [weak self] id in
            guard let self, let workspace = self.linkWorkspace,
                  let tab = self.newTabPageTabs().first(where: { $0.id == id }) else { return }
            workspace.performCommandBar(.tab(tab), opensInNewTab: false, from: self)
        }
        startPage.pictureForOrigin = { [weak self] url in
            guard let self, let tab = self.newTabPageTab(showing: url) else { return nil }
            return self.tabOverview.snapshots.image(for: tab.id)
        }
        startPage.downloads = { [weak self] in
            let isPrivate = self?.session.isPrivate ?? false
            let items = DownloadCoordinator.shared.list.items.filter { $0.isPrivate == isPrivate }
            return items.filter(\.phase.isActive) + items.filter { !$0.phase.isActive }.sorted { $0.date > $1.date }.prefix(5)
        }
        startPage.onCancelDownload = { DownloadCoordinator.shared.cancel(id: $0) }
        startPage.onRevealDownload = { item in
            if let url = item.finalURL ?? item.destination { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        startPage.controlRoom = StartPageControlRoom(
            nowPlaying: { [weak self] in self.flatMap { $0.paletteNowPlayingProvider?($0) } ?? [] },
            sessions: { [weak self] in self.flatMap { $0.paletteSessionsProvider?($0) } ?? [] },
            activity: { [weak self] in
                let rows = self?.linkWorkspace?.activityRows() ?? []
                let playing = (self.flatMap { $0.paletteNowPlayingProvider?($0) } ?? []).filter(\.playing).count
                return (rows.filter { $0.state != .asleep }.count, rows.filter { $0.state == .asleep }.count, playing)
            },
            toggleMedia: { [weak self] id in self?.linkWorkspace?.toggleMedia(tab: id) },
            goToTab: { [weak self] tab in
                guard let self, let workspace = self.linkWorkspace else { return }
                workspace.performCommandBar(.tab(tab), opensInNewTab: false, from: self)
            },
            switchSession: { [weak self] space in
                guard let self, let workspace = self.linkWorkspace else { return }
                workspace.performCommandBar(.space(space), opensInNewTab: false, from: self)
            },
            newSession: { NSApp.sendAction(#selector(AppDelegate.makeNewSpace(_:)), to: nil, from: nil) },
            openTabActivity: { [weak self] in self?.showLibrary(.activity) }
        )
    }

    /// View ▸ Customize New Tab Page… (`mac-start-page-customize`; it was Edit New Tab Page, D12).
    @objc func editNewTabPage(_ sender: Any?) {
        guard canEditNewTabPage else { return }
        startPage.editing = true
    }

    /// Only where the page's corner button is on screen to anchor the panel: not under the player.
    var canEditNewTabPage: Bool {
        addressOverlay?.presentation == .docked && !startPage.isPrivate && startPage.playingItem == nil
    }

    private func newTabPageTabs() -> [CommandBarTab] {
        (paletteSessionsProvider?(self) ?? []).flatMap(\.tabs)
    }

    /// The tab of this window's profile showing `url`'s scheme, host and port (D8).
    private func newTabPageTab(showing url: URL) -> CommandBarTab? {
        newTabPageTabs().first { tab in
            guard let shown = tab.url else { return false }
            return shown.host?.lowercased() == url.host?.lowercased() && shown.port == url.port && shown.scheme == url.scheme
        }
    }

    private func clearStartPageHooks() {
        startPage.onOpenURL = nil
        startPage.onShowAllReadingList = nil
        startPage.onPlay = nil
    }

    private func presentCommandBar(text: String, selectAll: Bool) {
        guard window != nil else { return }
        // The bar anchors to the field's settled frame.
        foldHost?.settleNow()
        tabOverview.dismiss()
        if linkPreview.session != nil { linkPreview.dismiss() }
        page.dismissFind()
        closeCommandBar()
        commandBarMode = .suggestions
        _ = ensureCommandBar()
        raiseAddress()
        browserToolbar.addressView.focusAddress(text: text, selectAll: selectAll)
    }

    // MARK: The address field (`mac-card-chrome` D4)

    /// A blank New Tab: the field rests on it instead of rising, centred in the Address Field
    /// style and docked at the head of the New Tab page in the Start Page style (`mac-new-tab-page` D2).
    private var addressRests: Bool {
        session.isEmptyNewTab
    }

    /// ↓ or Tab from the docked field, empty and without suggestions: the page's first item
    /// takes the keyboard (`mac-new-tab-page` D4).
    private func enterNewTabPageFocus() -> Bool {
        guard addressOverlay?.presentation == .docked, browserToolbar.addressView.query.isEmpty,
              !isCommandBarPresented, !startPage.editing, startPage.focusFirst(), let window else { return false }
        browserToolbar.addressView.endEditing()
        window.makeFirstResponder(pageHost.view)
        return true
    }

    /// While the page has the keyboard: arrows move, Return opens, Space plays, Escape, ⇧Tab
    /// or ↑ from the first item give the field the keyboard back. Typing goes to the field.
    /// ⌥C, ⌥V and ⌥A on the selected pane's certificate warning (mac-certificate-remember).
    /// One of these keys trusts a certificate for good, so they are claimed narrowly
    /// (`mac-controls` D6): only while the warning's own row or nothing has the keyboard, with
    /// no sheet, preview or other surface up, and only once the warning has been showing for
    /// `certificateKeyDelay`: a key typed at the page that was there a moment ago does nothing.
    /// A held key's repeats are swallowed, never acted on and never passed on. The window
    /// hands over only its own key events, so this is the key window's warning.
    private func routeCertificateWarningKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, !closed, canInteract?() != false,
              session.canVisitDespiteCertificate, session.isSelectedPagePane,
              let window, window.attachedSheet == nil,
              libraryController == nil, !tabOverview.isPresented, !isCommandBarPresented,
              linkPreview.session == nil, !SurfaceKeys.isComposing(in: window) else { return false }
        let responder = window.firstResponder
        var free: Bool = responder == nil || responder === window || responder === window.contentView
        var view: NSView? = responder as? NSView
        while !free, let current = view {
            free = (current as? LoadFailureActionRow)?.session === session
            view = current.superview
        }
        guard free else { return false }
        let show: Bool = SurfaceKeys.showCertificate.matches(event)
        let visit: Bool = SurfaceKeys.visitAnyway.matches(event)
        // Not the warning's key where Always Visit isn't offered (a private window).
        let always: Bool = session.canAlwaysVisitDespiteCertificate && SurfaceKeys.alwaysVisit.matches(event)
        guard show || visit || always else { return false }
        let age: TimeInterval = Date().timeIntervalSince(session.failedLoadSince)
        if event.isARepeat || age < Self.certificateKeyDelay { return true }
        if show { session.showFailedCertificate() }
        else if visit { session.visitDespiteCertificate() }
        else { session.alwaysVisitDespiteCertificate() }
        return true
    }

    /// How long a certificate warning shows before its ⌥ keys act.
    #if DEBUG
    static var certificateKeyDelay: TimeInterval = 1
    #else
    static let certificateKeyDelay: TimeInterval = 1
    #endif

    #if DEBUG
    func testingRouteCertificateWarningKey(_ event: NSEvent) -> Bool { routeCertificateWarningKey(event) }
    #endif

    private func routeNewTabPageKey(_ event: NSEvent) -> Bool {
        // Escape with the keyboard on neither the field nor an item (after a click on the page)
        // still leaves edit mode, then the player (D4).
        if startPage.focused == nil, event.type == .keyDown, event.keyCode == 53,
           addressOverlay?.presentation == .docked, !browserToolbar.addressView.editing {
            if startPage.editing { startPage.editing = false; return true }
            if startPage.playingItem != nil { startPage.stopPlayingHere(); return true }
            return false
        }
        guard startPage.focused != nil else { return false }
        // ⌘, ⌃ and ⌥ keep their shortcuts; only ⌘Return opens an item in a new tab.
        let held = event.modifierFlags.intersection([.command, .control, .option])
        if !held.isEmpty, !(held == .command && (event.keyCode == 36 || event.keyCode == 76)) {
            startPage.focused = nil
            return false
        }
        guard addressOverlay?.presentation == .docked, event.type == .keyDown,
              window?.attachedSheet == nil else {
            startPage.focused = nil
            return false
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.keyCode {
        case 123, 126:
            if !startPage.moveFocus(by: -1) { returnToDockedField() }
        case 124, 125:
            _ = startPage.moveFocus(by: 1)
        case 48:
            if flags.contains(.shift) { if !startPage.moveFocus(by: -1) { returnToDockedField() } }
            else { _ = startPage.moveFocus(by: 1) }
        case 36, 76:
            startPage.activateFocused(newTab: flags.contains(.command))
            startPage.focused = nil
        case 49:
            if case .playlist = startPage.focused { startPage.activateFocused(newTab: false); startPage.focused = nil }
            else { return true }
        case 53:
            returnToDockedField()
        default:
            // Anything typed goes back to the field.
            startPage.focused = nil
            return routeTypingToRestingField(event)
        }
        return true
    }

    private func returnToDockedField() {
        startPage.focused = nil
        browserToolbar.addressView.focusAddress(text: session.addressDraft ?? "", selectAll: false)
    }

    /// The field's anchor for the password prompt: the field when it shows, else the pane's corner.
    private var addressAnchor: NSView {
        let field = browserToolbar.addressView.field
        if addressOverlay?.presentation != .away, !field.isHiddenOrHasHiddenAncestor { return field }
        layoutAddressOverlay()
        return paneCornerAnchor
    }

    private func raiseAddress() {
        addressRaised = !addressRests
        // Raised over a blank tab (Start Page style): it goes when that tab shows a page.
        addressRaisedOverBlank = addressRaised && session.isEmptyNewTab
        // A resting field taking focus here must not be focused again by the presentation.
        if addressRests { restingFocusSession = session }
        updateAddressPresentation()
        installAddressClickMonitor()
    }

    /// While the field is raised, a press outside it (the sidebar, the frame, a pane
    /// beside it) puts it away, as Search's field does. The cover handles its own click
    /// and also gives the page the keyboard.
    private var addressClickMonitor: Any?
    private var shieldsCloseObserver: NSObjectProtocol?
    private func installAddressClickMonitor() {
        guard addressRaised, addressClickMonitor == nil else { return }
        addressClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.addressRaised, let window = self.window, event.window === window,
                      let overlay = self.addressOverlay, let frame = window.contentView?.superview else { return }
                let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil))
                if let hit, hit.isDescendant(of: overlay) { return }
                self.putAwayAddress(focusPage: false)
            }
            return event
        }
    }
    private func removeAddressClickMonitor() {
        if let addressClickMonitor { NSEvent.removeMonitor(addressClickMonitor) }
        addressClickMonitor = nil
    }

    /// Puts a raised field away. `focusPage` hands the keyboard back to the page (Escape,
    /// ⌘L, a click on the cover); other callers leave focus where it went.
    private func putAwayAddress(focusPage: Bool) {
        let wasRaised = addressRaised
        closeCommandBar()
        browserToolbar.addressView.endEditing()
        addressRaised = false
        updateAddressPresentation()
        if focusPage, wasRaised, let window, !closed {
            window.makeFirstResponder(session.showingPage ? (session.webView ?? pageHost.view) : pageHost.view)
        }
    }

    private func putAwayAfterFocusLoss() {
        guard !closed, addressRaised, let overlay = addressOverlay, let window, window.isKeyWindow,
              !browserToolbar.addressView.editing, shieldsPopover?.isShown != true else { return }
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: overlay) { return }
        putAwayAddress(focusPage: false)
    }

    private func layoutAddressOverlay() {
        guard let overlay = addressOverlay else { return }
        let pane = pageHost.activePaneFrame
        overlay.paneFrame = overlay.convert(pane, from: pageHost.view)
        let corner = pageHost.view.isFlipped
            ? NSPoint(x: pane.maxX - 16, y: pane.minY + 8) : NSPoint(x: pane.maxX - 16, y: pane.maxY - 9)
        paneCornerAnchor.frame = NSRect(origin: corner, size: NSSize(width: 1, height: 1))
    }

    /// Settles where the field is: raised on demand, resting on a blank New Tab in the
    /// Address Field style, otherwise away. A newly shown resting field takes focus.
    private func updateAddressPresentation(animated: Bool = true) {
        guard !closed, let overlay = addressOverlay else { return }
        // A raised field takes the pane controls' place, and gives it back.
        defer { pageHost.refreshControls() }
        let rests = addressRests
        // A Start Page tab that loads a page (a Favorite, a suggestion) takes the field with it.
        if addressRaised, addressRaisedOverBlank, !session.isEmptyNewTab { addressRaised = false }
        if !addressRaised { removeAddressClickMonitor() }
        let target: AddressOverlayView.Presentation
        if addressRaised, !rests {
            target = .raised(cover: !session.isEmptyNewTab)
        } else if rests {
            target = BrowserAppearanceSettings.shared.newTabStyle == .startPage ? .docked : .resting
        } else {
            target = .away
        }
        if target != .docked {
            startPage.query = ""
            startPage.focused = nil
            startPage.editing = false
        }
        layoutAddressOverlay()
        overlay.showsPrivateNote = session.isPrivate
        let leaving = target == .away && overlay.presentation != .away
        overlay.setPresentation(target, animated: animated)
        if leaving, browserToolbar.addressView.field.currentEditor() != nil, let window {
            // A hidden field never keeps the keyboard (a New Tab that loaded, the style
            // switched to Start Page): the page takes it.
            window.makeFirstResponder(session.showingPage ? (session.webView ?? pageHost.view) : pageHost.view)
        }
        guard rests else {
            restingFocusSession = nil
            return
        }
        addressRaised = false
        removeAddressClickMonitor()
        guard restingFocusSession !== session else { return }
        // This tab's draft, even when focus has to wait (a sheet, the Library, the overview).
        browserToolbar.addressView.setQuery(session.addressDraft ?? "")
        // `setQuery` doesn't report a change: the page takes this tab's draft itself (D3).
        if target == .docked { startPage.query = session.addressDraft ?? "" }
        // Selecting a New Tab or launching onto one focuses its field, draft kept. The tab
        // overview and the Library keep the keyboard while they're open.
        guard libraryController == nil, !tabOverview.isPresented, canInteract?() != false,
              window?.attachedSheet == nil else { return }
        restingFocusSession = session
        browserToolbar.addressView.focusAddress(text: session.addressDraft ?? "", selectAll: false)
    }

    /// Printable keys typed on a blank New Tab's bare page go into its resting field.
    private func routeTypingToRestingField(_ event: NSEvent) -> Bool {
        guard addressOverlay?.presentation.isRestingOnNewTab == true, !browserToolbar.addressView.editing,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let text = event.characters, !text.isEmpty,
              text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0)
                  && !(0xF700...0xF8FF).contains($0.value) }),
              let window, window.attachedSheet == nil else { return false }
        if let responder = window.firstResponder as? NSView,
           responder is NSTextView || !(responder === pageHost.view || responder.isDescendant(of: pageHost.view)) {
            return false
        }
        browserToolbar.addressView.focusAddress(text: browserToolbar.addressView.query, selectAll: false)
        // Not consumed: the window delivers this key to the field's editor, through the input
        // method, so dead keys and IME composition start right.
        return false
    }

    private func ensureCommandBar() -> CommandBarPanelController {
        if let commandBar { return commandBar }
        let bar = CommandBarPanelController()
        bar.anchor = { [weak self] in
            self?.browserToolbar.addressView.convert(self?.browserToolbar.addressView.bounds ?? .zero, to: nil) ?? .zero
        }
        bar.queryProvider = { [weak self] in self?.commandBarQuery ?? "" }
        // The panel's echo of the typed text when it opens leaves a completion the field shows
        // in place (`mac-address-suggestions` D7).
        bar.querySetter = { [weak self] text in
            guard let self, self.inlineCompletion?.typed != text else { return }
            self.browserToolbar.addressView.setQuery(text)
        }
        bar.onKeyDown = { [weak self] event in
            guard let self, self.commandBarMode == .tabs, !self.commandBarFieldIsFocused else { return false }
            switch event.keyCode {
            case 53: return self.handleAddressCommand(#selector(NSResponder.cancelOperation(_:)))
            case 125: return self.handleAddressCommand(#selector(NSResponder.moveDown(_:)))
            case 126: return self.handleAddressCommand(#selector(NSResponder.moveUp(_:)))
            case 36, 76: return self.handleAddressCommand(#selector(NSResponder.insertNewline(_:)), key: event)
            default:
                guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                      let text = event.characters, !text.isEmpty,
                      text.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
                let address = self.browserToolbar.addressView
                address.focusAddress(text: "", selectAll: false)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isCommandBarPresented, self.commandBarMode == .tabs else { return }
                    self.browserToolbar.addressView.field.currentEditor()?.insertText(text)
                }
                return true
            }
        }
        bar.onPresentationChange = { [weak self] presented in
            if presented { self?.compactMode.holdBegan(.commandBar) }
            else { self?.compactMode.holdEnded(.commandBar) }
        }
        bar.onQueryChange = { [weak self] text in
            self?.addressQueryChanged(text)
        }
        bar.onPerform = { [weak self] row, newTab in
            guard let self else { return }
            let typed = self.commandBarQuery
            self.closeCommandBar()
            self.browserToolbar.addressView.endEditing()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.performingQuery = typed
                defer { self.performingQuery = nil }
                self.performCommandBar(row, newTab: newTab)
            }
        }
        bar.onClose = { [weak self] in
            self?.rankGeneration += 1
            self?.commandBarMode = .suggestions
        }
        commandBar = bar
        return bar
    }

    private func closeCommandBar() {
        rankGeneration += 1
        // The completion stays known until the field stops editing: a chosen row closes the
        // panel before it opens, and learns from the typed text (D7).
        lastTypedQuery = ""
        completionPaused = false
        commandBar?.closeBar()
    }

    private func currentLibraryIdentity() -> LibraryIdentity {
        LibraryIdentity(
            profileID: session.isPrivate ? nil : spaceKey?.profileID,
            isPrivate: session.isPrivate
        )
    }

    /// Drops Favorites and history when the window's profile or privacy changes.
    private func adoptLibraryIdentity() {
        let next = currentLibraryIdentity()
        guard next != libraryIdentity else { return }
        libraryIdentity = next
        favoriteCache = []
        historyCache = []
        historyQuery = nil
        if isCommandBarPresented {
            applyRanked(commandBarQuery)
        }
    }

    private func refreshCommandBar(query: String, mode: CommandBarMode? = nil) {
        if let mode { commandBarMode = mode }
        if commandBarMode == .tabs {
            rankGeneration += 1
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let tabs = (tabsModeProvider?() ?? []).sorted { lhs, rhs in
                let l = lhs.id == session.id ? -1 : (recentTabIDs.firstIndex(of: lhs.id) ?? Int.max)
                let r = rhs.id == session.id ? -1 : (recentTabIDs.firstIndex(of: rhs.id) ?? Int.max)
                return l < r
            }.filter { tab in
                needle.isEmpty || tab.title.localizedStandardContains(needle) || tab.host.localizedStandardContains(needle)
            }
            commandBar?.setRows(Array(tabs.prefix(CommandBarModel.rowLimit)).map(CommandBarRow.tab), keepsEditingWhenEmpty: true)
            return
        }
        rankGeneration += 1
        let generation = rankGeneration
        adoptLibraryIdentity()
        let identity = currentLibraryIdentity()
        if historyQuery != query {
            historyCache = []
            historyQuery = query
        }
        applyRanked(query)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !session.isPrivate, trimmed.utf8.count <= 8_192 else { return }
        guard let profileID = spaceKey?.profileID else { return }
        guard let library = commandLibrary else {
            favoriteCache = []
            historyCache = []
            applyRanked(query)
            return
        }
        Task { @MainActor [weak self] in
            let favorites = (try? await library.bookmarks(profileID: profileID)) ?? []
            let history = (try? await library.commandBarHistory(
                matching: trimmed,
                limit: CommandBarModel.historyFetchLimit,
                profileID: profileID
            )) ?? []
            guard let self, generation == self.rankGeneration, self.isCommandBarPresented else { return }
            guard self.currentLibraryIdentity() == identity else { return }
            self.favoriteCache = favorites.map(Self.location(from:))
            self.historyCache = history.map(Self.location(from:))
            self.applyRanked(query)
        }
    }

    private func applyRanked(_ query: String) {
        var input = commandBarProvider?(self, query, favoriteCache, historyCache) ?? CommandBarInput(
            query: query,
            engine: .current,
            isPrivate: session.isPrivate,
            windowID: windowID ?? UUID(),
            tabs: [],
            spaces: [],
            favorites: [],
            history: [],
            commands: []
        )
        input.currentTabID = closableTabID
        input.servers = LocalServersMonitor.shared.servers
        input.commands += LibrarySection.allCases.map {
            CommandBarCommandOffer(kind: $0.showCommand, title: $0.title, enabled: commandLibrary != nil, tabID: nil)
        }
        var rows = CommandBarModel.rank(input)
        // The completion, when the field shows one, is the row Return opens.
        if let completion = updateInlineCompletion(query: query, rows: rows), rows.first?.id == "commandBar.address" {
            rows[0] = .address(CommandBarAddress(url: completion.url, title: completion.text, subtitle: "", isSearch: false))
        }
        commandBar?.setRows(rows)
    }

    /// The field editor's selection moved. A caret move or a click while the completion
    /// shows accepts it: the field's text is now the person's, so the next Delete takes one
    /// character and nothing completes back (D7).
    func addressSelectionChanged(_ editor: NSTextView) {
        guard !applyingCompletion, let completion = inlineCompletion, editor.string == completion.text else { return }
        let typedLength = (completion.typed as NSString).length
        let rest = NSRange(location: typedLength, length: (completion.text as NSString).length - typedLength)
        guard editor.selectedRange() != rest else { return }
        inlineCompletion = nil
        lastTypedQuery = completion.text
    }

    /// Shows the completion in the field (`mac-address-suggestions` D7): only while the field
    /// holds exactly what was typed with the caret at its end (or this completion, unchanged),
    /// never while composing marked text, in Tabs mode, or after a deletion. The rest is
    /// selected, so typing over it or Delete takes it away. Setting the editor's text sends no
    /// change notification, so the typed text stays the query.
    private func updateInlineCompletion(query: String, rows: [CommandBarRow]) -> (text: String, url: URL)? {
        guard commandBarMode == .suggestions, !completionPaused, !session.isPrivate,
              let editor = browserToolbar.addressView.field.currentEditor() as? NSTextView, !editor.hasMarkedText() else {
            inlineCompletion = nil
            return nil
        }
        let shown = editor.string as NSString
        let typedLength = (query as NSString).length
        let showsTyped = shown as String == query && editor.selectedRange() == NSRange(location: typedLength, length: 0)
        let showsOwn = inlineCompletion.map { own in
            own.typed == query && shown as String == own.text
                && editor.selectedRange() == NSRange(location: typedLength, length: shown.length - typedLength)
        } ?? false
        guard showsTyped || showsOwn else {
            inlineCompletion = nil
            return nil
        }
        guard let completion = CommandBarModel.inlineCompletion(typed: query, rows: rows) else {
            if showsOwn {
                applyingCompletion = true
                defer { applyingCompletion = false }
                editor.string = query
                editor.selectedRange = NSRange(location: typedLength, length: 0)
            }
            inlineCompletion = nil
            return nil
        }
        applyingCompletion = true
        defer { applyingCompletion = false }
        if editor.string != completion.text { editor.string = completion.text }
        editor.selectedRange = NSRange(location: typedLength, length: (completion.text as NSString).length - typedLength)
        inlineCompletion = (typed: query, text: completion.text, url: completion.url)
        return completion
    }

    private func performCommandBar(_ row: CommandBarRow, newTab: Bool) {
        guard !closed, canInteract?() != false else { return }
        if case let .command(offer) = row, let section = offer.kind.librarySection {
            showLibrary(section)
            return
        }
        if let commandBarPerformer {
            commandBarPerformer(self, row, newTab)
            return
        }
        guard case let .address(address) = row else { return }
        // A search submits what was typed, so it counts as a search (D2).
        session.addressText = address.isSearch ? commandBarQuery : address.url.absoluteString
        submitAddress()
    }

    func scheduleStartPageReload() {
        guard !closed else { return }
        startPageGeneration += 1
        let generation = startPageGeneration
        let isPrivate = session.isPrivate
        let profileID = isPrivate ? nil : spaceKey?.profileID
        startPage.note(isPrivate: isPrivate, profileID: profileID)
        installStartPageTracking()
        guard !isPrivate, let profileID, let library = commandLibrary else { return }
        Task { @MainActor [weak self] in
            let bookmarks = (try? await library.bookmarks(profileID: profileID)) ?? []
            let reading = (try? await library.readingList(profileID: profileID)) ?? []
            guard let self, generation == self.startPageGeneration, !self.closed else { return }
            guard !self.session.isPrivate, self.spaceKey?.profileID == profileID else { return }
            let playlist = PlaylistCenter.model
            let words = ReadingListWords.prune(keeping: Set(reading.map(\.id)), profileID: profileID)
            let content = StartPageContent.make(
                bookmarks: bookmarks,
                reading: reading,
                words: words,
                recentlyPlayed: playlist?.recentlyPlayed ?? [],
                added: playlist?.allItems ?? [],
                profileID: profileID,
                profilePresence: Self.playlistOriginPresence
            )
            ReadingListCapture.pending[profileID] = Set(content.reading.filter { !$0.hasPreview }.map(\.url))
            self.startPage.show(content)
        }
    }

    private func installStartPageTracking() {
        let generation = startPageGeneration
        let library = commandLibrary
        withObservationTracking {
            _ = library?.revision
            _ = library?.bookmarkRevision
            _ = library?.readingListRevision
            _ = PlaylistCenter.model?.recentlyPlayed
            _ = PlaylistCenter.model?.totalCount
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.startPageGeneration, !self.closed else { return }
                self.scheduleStartPageReload()
            }
        }
    }

    private static func location(from bookmark: BrowserLibraryStore.Bookmark) -> CommandBarLocation {
        CommandBarLocation(
            id: bookmark.id,
            url: bookmark.url,
            title: bookmark.title,
            visitCount: 0,
            recency: bookmark.created
        )
    }

    private static func location(from entry: BrowserLibraryStore.HistoryEntry) -> CommandBarLocation {
        CommandBarLocation(
            id: entry.id,
            url: entry.url,
            title: entry.title,
            visitCount: entry.visitCount,
            recency: entry.lastVisit,
            score: entry.score,
            scoreAt: entry.scoreAt,
            pickExact: entry.pickExact,
            pickPrefix: entry.pickPrefix
        )
    }

    /// Private windows always show an app-owned mode label. Page titles never replace it.
    private static func displayTitle(_ sessionTitle: String, isPrivate: Bool) -> String {
        guard isPrivate else { return sessionTitle }
        let subject = sessionTitle.isEmpty ? "Rain" : sessionTitle
        return "Private — \(subject)"
    }
}



