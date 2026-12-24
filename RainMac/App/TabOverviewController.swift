// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import QuartzCore
import WebKit

/// Native, page-column overlay. Presentation never waits for WebKit capture.
@MainActor
final class TabOverviewController: NSViewController, NSSearchFieldDelegate {
    let snapshots = TabOverviewSnapshotStore()
    let search = NSSearchField()
    private let effect = NSVisualEffectView()
    private let dim = NSView()
    private let scroll = NSScrollView()
    private let grid = OverviewCanvas()
    private let empty = NSTextField(labelWithString: "No Tabs Found")
    /// Pinned tiles are profile-wide, so they appear in every space's overview.
    /// Headers separate them from the space's own tabs.
    private let pinnedHeader = NSTextField(labelWithString: "Pinned")
    private let spaceHeader = NSTextField(labelWithString: "")
    private var pinnedCount = 0
    private var sectionedPinned = 0
    private var retainedCards: [UUID: TabOverviewCard] = [:]
    private var newTabCard: TabOverviewCard?
    private var allItems: [SidebarModel.Item] = []
    private(set) var displayedItems: [SidebarModel.Item] = []
    private(set) var cards: [TabOverviewCard] = []
    private(set) var highlightedIndex = 0
    private var accessibilityObserver: NSObjectProtocol?
    private weak var priorResponder: NSResponder?
    private var closing = false
    private var columns = 1
    private var presentationGeneration = MotionGeneration()
    private var zoomLayer: CALayer?
    private var zoomCardID: UUID?
    private var zoomImage: NSImage?
    private var preparingPresentation = false
    private var layingOut = false
    private weak var pageClip: NSView?
    var onPresentationChange: ((Bool) -> Void)?
    /// The selection (`mac-tab-selection` D3): what the actions bar acts on. The focus is
    /// `highlightedIndex`.
    private(set) var selection = OverviewSelection()
    private var actionBarGeneration = MotionGeneration()
    let actionBar = TabOverviewActionBar(frame: .zero)
    /// New Session… with a name and the selected tabs; Move to Session with the session's key.
    var onNewSession: ((String, [UUID]) -> Void)?
    var onMoveToSession: (([UUID], SpaceKey) -> Void)?
    /// Move to Session's menu rows: every session of the profile in sidebar order, the current
    /// one included.
    var sessionChoices: (() -> [TabOverviewActionBar.SessionChoice])?
    /// Whether a card can be selected: not a pinned tile.
    var canSelect: ((UUID) -> Bool)?
    /// Whether a card can move to another session or be dragged: not a tile, not private.
    var canMove: ((UUID) -> Bool)?
    /// Close these tabs together (the window shows the toast that restores them).
    var onCloseTabs: (([UUID]) -> Void)?
    /// ⌘Z while the grid has the keyboard: the toast's Restore, if it shows one.
    var onUndo: (() -> Bool)?
    /// The focus card a close leaves behind, kept across the rebuild that follows it.
    private var pendingFocus: UUID?
    /// Restored tabs to select once their cards are back.
    private var pendingSelect: Set<UUID> = []
    /// A selection rectangle's view, while one is drawn.
    private var rectangle: OverviewRectangleView?
    /// Whether these tabs can share a new split, in this order (`mac-tab-overview`).
    var canSplit: (([UUID]) -> Bool)?
    /// Split these tabs in this layout, the last argument active; false when the window refused.
    var onSplit: (([UUID], Session2Split.Layout, UUID) -> Bool)?
    /// Where the active pane of the window's split comes to rest, in window coordinates.
    var restingPaneFrame: (() -> NSRect?)?
    /// The whole page area (every pane of a split), whose shape the cards take.
    var pageAreaSize: (() -> NSSize?)?
    /// The split each card stands for, by the card's tab: the split and its panes in order.
    private var splits: [UUID: (split: Session2Split, panes: [SidebarModel.Item])] = [:]
    /// A tab drag over the overview: what is dragged, where it would land, and its ticks.
    private var dragged: UUID?
    private var draggingFromCard = false
    private var landing: (target: UUID, leading: Bool)?
    private var landingFeedback = FeedbackRegion<Landing?>()
    private struct Landing: Equatable { let target: UUID; let leading: Bool }
    /// The keyboard has moved the highlight since the overview opened: its focus ring shows.
    private var keyboardFocusShown = false
    /// The surface key that last acted, while it is held.
    private var heldSurfaceKey: UInt16?
    var onChoose: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onNewTab: (() -> Void)?
    var canInteract: (() -> Bool)?
    var favicon: ((SidebarModel.Item) -> NSImage?)?
    var pageBackground: ((UUID) -> NSColor?)?
    /// A New Tab's picture, by tab: what it shows in the New Tab style in effect, at its own
    /// size (a split pane's share). The second argument is whether a card stands for the tab
    /// (only that pane shows the resting field); the third retakes a live page.
    var startPagePicture: ((UUID, Bool, Bool) -> NSImage?)?
    /// Whether a tab shows the start page now (not a failure on an empty tab).
    var showsStartPage: ((UUID) -> Bool)?
    private var startPageImages: [UUID: NSImage] = [:]
    // Desired state changes immediately; the retained exit stays attached until
    // its generation completes. The toolbar can therefore reopen during exit.
    var isPresented: Bool { isAttached && !closing }
    private var isAttached: Bool { isViewLoaded && view.superview != nil }

    override func loadView() {
        let root = OverviewRoot(frame: .zero)
        root.onEscape = { [weak self] in self?.dismiss() }
        root.onPinchOut = { [weak self] in self?.dismiss() }
        root.onLayout = { [weak self] in self?.layoutGrid() }
        root.onAppearanceChange = { [weak self] in self?.applyAccessibilityPreferences() }
        root.onDrag = { [weak self] info, phase in self?.handleDrag(info, phase: phase) ?? [] }
        root.wantsLayer = true
        root.setAccessibilityIdentifier("tabOverview")
        view = root
        effect.material = .underPageBackground
        effect.blendingMode = .withinWindow
        effect.state = .active
        dim.wantsLayer = true
        for child in [effect, dim, scroll, search, empty] { child.wantsLayer = true }
        grid.wantsLayer = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = grid
        scroll.setAccessibilityIdentifier("tabOverview.grid")
        scroll.setAccessibilityLabel("Tabs")
        search.placeholderString = "Search Tabs"
        search.setAccessibilityLabel("Search Tabs")
        // The small field (`mac-controls`): stock, a size up, the system's ring; ⌘F is the
        // overview's own key for it.
        search.controlSize = .large
        search.toolTip = "Search Tabs (⌘F)"
        search.setAccessibilityIdentifier("tabOverview.search")
        search.delegate = self
        search.sendsSearchStringImmediately = true
        empty.alignment = .center
        empty.font = .systemFont(ofSize: 20, weight: .medium)
        for child in [effect, dim, scroll, search, empty] { root.addSubview(child) }
        actionBar.isHidden = true
        actionBar.sessionChoices = { [weak self] in self?.sessionChoices?() ?? [] }
        actionBar.onClear = { [weak self] in self?.clearSelection(byMouse: true) }
        actionBar.onSelectAll = { [weak self] in self?.selectAllShown(byMouse: true) }
        actionBar.onOpen = { [weak self] in self?.openSelected() }
        actionBar.onClose = { [weak self] in self?.closeSelection() }
        actionBar.onNewSession = { [weak self] name in
            guard let self, !self.selection.isEmpty else { return }
            self.onNewSession?(name, self.selectedIDs)
        }
        actionBar.onMove = { [weak self] key in self?.moveSelected(to: key) }
        actionBar.onSplitView = { [weak self] in self?.splitSelected() }
        root.addSubview(actionBar)
        for header in [pinnedHeader, spaceHeader] {
            header.font = .systemFont(ofSize: 13, weight: .semibold)
            header.textColor = .secondaryLabelColor
            header.lineBreakMode = .byTruncatingTail
            header.isHidden = true
            grid.addSubview(header)
        }
        grid.onLayout = { [weak self] in self?.layoutGrid() }
        grid.onPress = { [weak self] event in self?.trackRectangle(from: event) }
        snapshots.onChange = { [weak self] in self?.refreshImages() }
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: NSWorkspace.shared, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isAttached else { return }
                self.applyAccessibilityPreferences()
                self.settleForAccessibilityChange()
            }
        }
    }

    func present(over parent: NSView) {
        loadViewIfNeeded()
        guard !isPresented else { return }
        let capturedSession = (parent.window?.windowController as? BrowserWindowController)?.session
        // A start or error page would zoom a white picture of its hidden web view.
        if let capturedSession, !TabOverviewSnapshotStore.showsWebContent(capturedSession) {
            snapshots.remove(capturedSession.id)
        }
        // Taken before the cards are built, so a New Tab card and its zoom have it at once.
        takeStartPagePictures(fresh: true)
        // Nothing is selected at open; ranges start at the current card (`mac-tab-selection` D3).
        selection.reset(anchor: allItems.first(where: \.isSelected)?.id)
        pendingFocus = nil
        pendingSelect = []
        actionBar.endNaming()
        keyboardFocusShown = false
        presentResolved(over: parent)
        // Capture only after attaching and starting the cached/placeholder fade.
        // Neither the visible overlay nor its focus waits for a WebKit callback.
        guard let selected = allItems.first(where: { $0.isSelected }), selected.isLoaded,
              let capturedSession, TabOverviewSnapshotStore.canCapture(capturedSession),
              let pageClip, let web = findWebView(in: pageClip), web === capturedSession.webView,
              web.bounds.width > 0, web.bounds.height > 0 else { return }
        let token = presentationGeneration.value
        let url = web.url
        let document = capturedSession.faviconDocumentGeneration
        let originalWindow = parent.window
        let configuration = WKSnapshotConfiguration()
        configuration.rect = web.bounds
        configuration.snapshotWidth = NSNumber(value: Double(TabOverviewSnapshotStore.snapshotWidth))
        web.takeSnapshot(with: configuration) { [weak self, weak parent, weak web, weak capturedSession, weak originalWindow] image, _ in
            guard let self, self.presentationGeneration.isCurrent(token), self.isPresented,
                  let parent, let originalWindow, parent.window === originalWindow,
                  let capturedSession, TabOverviewSnapshotStore.canCapture(capturedSession),
                  capturedSession.id == selected.id, capturedSession.webView === web,
                  capturedSession.faviconDocumentGeneration == document,
                  (originalWindow.windowController as? BrowserWindowController)?.session === capturedSession,
                  web?.url == url,
                  self.allItems.first(where: { $0.isSelected })?.id == selected.id,
                  let image else { return }
            self.snapshots.install(image, for: capturedSession)
        }
    }

    private func presentResolved(over parent: NSView) {
        let reversing = isAttached
        closing = false
        let token = presentationGeneration.next()
        if !reversing {
            search.stringValue = ""
            priorResponder = parent.window?.firstResponder
            resolvePageClip(in: parent)
            view.frame = parent.bounds
            view.autoresizingMask = [.width, .height]
            parent.addSubview(view)
            preparingPresentation = true
            rebuild()
            view.layoutSubtreeIfNeeded()
            preparingPresentation = false
        } else {
            preparingPresentation = true
            rebuild()
            preparingPresentation = false
        }
        // The bar opens idle (`present` cleared the selection first).
        refreshSelection()
        // Open where the current tab is, not wherever the grid was last scrolled, with its
        // caption clear of the bar (60 pt up from the bottom, and 12 more). After the bar is
        // settled, so the grid has its room below the last row.
        if !reversing, let current = cards.first(where: { $0.item?.isSelected == true }) {
            let frame = current.frame
            grid.scrollToVisible(NSRect(x: frame.minX, y: frame.minY - 12, width: frame.width,
                                        height: frame.height + 12 + (actionBar.isHidden ? 12 : 72)))
        }
        onPresentationChange?(true)
        parent.setAccessibilityChildren([view])
        applyAccessibilityPreferences()
        parent.window?.makeFirstResponder(view)
        let selected = cards.first { $0.item?.isSelected == true }
        let moves = Motion.animates(view)
        let fades = moves || Motion.crossFades(view)
        if !reversing, fades {
            setChromeOpacity(0)
            for card in cards {
                setLayerValue(card.layer, "opacity", 0)
                if moves { ChromeTokens.centerScalePivot(card); setLayerValue(card.layer, "transform.scale", 0.96) }
            }
        }
        if !reversing, moves, let selected, selected.hasSnapshot, let item = selected.item,
           let image = previewImage(for: item) {
            let id = item.id
            createZoom(image: image, id: id, frame: pageRectangle(), radius: pageRadius)
        }
        // The zoom starts exactly over the page, so the backdrop can be whole at once:
        // fading it in let the live page show through around the shrinking snapshot.
        let zoomingIn = !reversing && zoomLayer != nil
        if zoomingIn { for child in [effect, dim] { setLayerValue(child.layer, "opacity", 1) } }
        fadeChrome(to: 1, duration: Motion.crossFades(view) ? Motion.reduced : Motion.overlayIn, backdrop: !zoomingIn)
        for card in cards {
            guard let layer = card.layer else { continue }
            if fades { Motion.fade(layer, to: 1, duration: Motion.crossFades(view) ? Motion.reduced : Motion.overlayIn) }
            if moves { Motion.move(layer, "transform.scale", to: 1, Motion.chrome) }
        }
        if moves, let selected, zoomLayer != nil {
            moveZoom(to: selected.convert(selected.snapshotBounds, to: view), radius: ChromeTokens.radiusCard, token: token) { [weak self] in
                self?.removeZoom()
            }
        } else if !fades {
            setChromeOpacity(1)
            removeZoom()
        } else if let zoomLayer {
            Motion.fade(zoomLayer, to: 0, duration: Motion.reduced) { [weak self] in
                guard let self, self.presentationGeneration.isCurrent(token) else { return }
                self.removeZoom()
            }
        }
    }

    func update(items: [SidebarModel.Item], pinnedCount: Int = 0, spaceTitle: String = "",
                splits: [UUID: (split: Session2Split, panes: [SidebarModel.Item])] = [:]) {
        allItems = items
        self.splits = splits
        self.pinnedCount = max(0, min(pinnedCount, items.count))
        spaceHeader.stringValue = spaceTitle.isEmpty ? "Tabs" : spaceTitle
        let liveIDs = Set(items.map(\.id))
        retainedCards = retainedCards.filter { liveIDs.contains($0.key) }
        if let zoomCardID,
           !items.contains(where: { $0.id == zoomCardID && $0.isLoaded })
            || (!closing && items.first(where: { $0.isSelected })?.id != zoomCardID) {
            removeZoom()
        }
        // A space or profile change while open must not keep the previous start page.
        if isAttached, !closing {
            takeStartPagePictures(fresh: false)
            rebuild()
            refreshSelection()
        }
    }

    /// A tab's picture: its page's snapshot, or the window's start page for a New Tab.
    private func previewImage(for item: SidebarModel.Item) -> NSImage? {
        if item.isStartPage { return showsStartPage?(item.id) == true ? startPageImages[item.id] : nil }
        return item.isLoaded ? snapshots.image(for: item.id) : nil
    }

    /// Each New Tab's picture, for the cards' tabs and every pane of their splits.
    private func takeStartPagePictures(fresh: Bool) {
        var pictures: [UUID: NSImage] = [:]
        for item in allItems where item.isStartPage { pictures[item.id] = startPagePicture?(item.id, true, fresh) }
        for group in splits.values {
            for pane in group.panes where pane.isStartPage && pictures[pane.id] == nil {
                pictures[pane.id] = startPagePicture?(pane.id, false, fresh)
            }
        }
        startPageImages = pictures
    }

    func refreshImages() {
        for card in cards {
            guard let item = card.item else { continue }
            var pictures: [UUID: NSImage] = [:]
            var icons: [UUID: NSImage] = [:]
            for tab in card.shownTabs {
                pictures[tab.id] = previewImage(for: tab)
                icons[tab.id] = favicon?(tab)
            }
            card.update(pictures: pictures, favicons: icons, background: pageBackground?(item.id))
        }
        if let zoomCardID, let item = allItems.first(where: { $0.id == zoomCardID }),
           let image = previewImage(for: item), let zoomLayer {
            updateZoomImage(image, in: zoomLayer)
        }
    }

    private func applyAccessibilityPreferences() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        effect.isHidden = SidebarAppearance.reduceTransparency
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(dark ? 0.10 : 0).cgColor
            view.layer?.backgroundColor = SidebarAppearance.reduceTransparency ? NSColor.windowBackgroundColor.cgColor : NSColor.clear.cgColor
            if let zoomCardID { zoomLayer?.backgroundColor = (pageBackground?(zoomCardID) ?? .windowBackgroundColor).cgColor }
        }
        dim.isHidden = SidebarAppearance.reduceTransparency
    }

    private func settleForAccessibilityChange() {
        guard Motion.reduceMotion else { return }
        let token = presentationGeneration.next()
        for card in cards {
            card.resetMotionIfNeeded()
            card.layer?.removeAnimation(forKey: "position.x")
            card.layer?.removeAnimation(forKey: "position.y")
            card.layer?.removeAnimation(forKey: "transform.scale")
        }
        if let zoomLayer {
            let source = zoomLayer.presentation() ?? zoomLayer
            let position = source.position
            let bounds = source.bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            zoomLayer.position = position
            zoomLayer.bounds = bounds
            zoomLayer.removeAnimation(forKey: "rain.overview.geometry")
            for plane in zoomLayer.sublayers ?? [] {
                plane.removeAnimation(forKey: "rain.overview.imageGeometry")
                plane.frame = OverviewImageFill.frame(for: imageSize(of: plane) ?? bounds.size, in: bounds.size, flipped: false)
            }
            CATransaction.commit()
        }
        if closing, let layer = view.layer {
            Motion.fade(layer, to: 0, duration: Motion.reduced) { [weak self] in self?.finishDismiss(token: token) }
        } else if let zoomLayer {
            Motion.fade(zoomLayer, to: 0, duration: Motion.reduced) { [weak self] in
                guard let self, self.presentationGeneration.isCurrent(token) else { return }
                self.removeZoom()
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) { keyboardFocusShown = true; rebuild(); refreshSelection() }
    func setQuery(_ text: String) { search.stringValue = text; rebuild(); refreshSelection() }

    private func rebuild() {
        let previous = pendingFocus ?? (cards.indices.contains(highlightedIndex) ? cards[highlightedIndex].item?.id : nil)
        pendingFocus = nil
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        displayedItems = allItems.filter {
            query.isEmpty || ($0.title + " " + $0.host).range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let oldCards = cards
        // Sections only for the full grid: a search result is one flat list.
        sectionedPinned = query.isEmpty ? pinnedCount : 0

        cards = displayedItems.map { item in
            let card = retainedCards[item.id] ?? TabOverviewCard(item: item)
            retainedCards[item.id] = card
            card.revive()
            let group = splits[item.id]
            card.update(item: item, panes: group?.panes ?? [], split: group?.split)
            card.onChoose = { [weak self] in self?.choose(item.id) }
            card.onClose = { [weak self] in self?.close(item.id) }
            card.onSelect = { [weak self] modifiers in self?.clickCard(item.id, modifiers: modifiers) }
            card.canDrag = { [weak self] in
                guard let self, self.isPresented, self.canInteract?() != false else { return false }
                // A split's card would carry one pane's picture as the whole split: not this round.
                return self.canMove?(item.id) != false && self.splits[item.id] == nil
            }
            card.onDragBegan = { [weak self] in self?.beginCardDrag(item.id) }
            card.onDragEnded = { [weak self] in self?.endCardDrag() }
            card.hoverAllowed = { [weak self] in self?.isPresented == true }
            card.actions = { [weak self] in self?.cardActions(for: item.id) ?? [] }
            card.setInSelection(selection.contains(item.id), animated: false)
            return card
        }
        if query.isEmpty {
            let add = newTabCard ?? TabOverviewCard(item: nil)
            newTabCard = add
            add.revive()
            add.onChoose = { [weak self] in
                guard let self, self.isPresented, self.canInteract?() != false else { return }
                // No zoom back into the page that was open: the new tab replaces it, and
                // its picture growing to full size first read as a flash of the old page.
                self.beginDismiss(chosenID: nil, zoomsIntoCurrent: false) { [weak self] in self?.onNewTab?() }
            }
            cards.append(add)
        }
        for old in oldCards where !cards.contains(where: { $0 === old }) { old.retire() }
        let inserted = cards.filter { $0.superview == nil }
        inserted.forEach { grid.addSubview($0) }
        highlightedIndex = previous.flatMap { id in cards.firstIndex { $0.item?.id == id } }
            ?? cards.firstIndex { $0.item?.isSelected == true } ?? 0
        if empty.isHidden != (!displayedItems.isEmpty || query.isEmpty) {
            Motion.crossFadeContents(of: view, duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
        }
        empty.isHidden = !displayedItems.isEmpty || query.isEmpty
        grid.setAccessibilityChildren(cards)
        refreshImages()
        layoutGrid()
        applyDragRoles()
        if !preparingPresentation {
            for card in inserted {
                guard let layer = card.layer else { continue }
                if Motion.animates(view) || Motion.crossFades(view) {
                    setLayerValue(layer, "opacity", 0)
                    Motion.fade(layer, to: 1, duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
                }
                if Motion.animates(view) {
                    ChromeTokens.centerScalePivot(card)
                    setLayerValue(layer, "transform.scale", 0.96)
                    Motion.move(layer, "transform.scale", to: 1, Motion.chrome)
                }
            }
        }
        markHighlight()
    }

    private func layoutGrid() {
        guard isViewLoaded, !layingOut else { return }
        layingOut = true
        defer { layingOut = false }
        applyAccessibilityPreferences()
        effect.frame = view.bounds
        dim.frame = view.bounds
        search.frame = NSRect(x: max(24, view.bounds.width - 284), y: view.bounds.height - 54, width: 260, height: 28)
        scroll.frame = NSRect(x: 0, y: 0, width: view.bounds.width, height: max(0, view.bounds.height - 74))
        empty.frame = NSRect(x: 24, y: view.bounds.midY, width: max(0, view.bounds.width - 48), height: 32)
        let bar = actionBar.preferredSize
        actionBar.frame = NSRect(x: (view.bounds.width - bar.width) / 2, y: 20, width: bar.width, height: bar.height).integral
        let available = max(1, scroll.contentSize.width - 48)
        let aspect = previewAspect
        // A card never runs past the grid's visible height: 12 above it, and the bar's top (60)
        // plus 12 below it while the bar shows.
        let room = max(120, scroll.contentSize.height - 12 - (actionBar.isHidden ? 20 : 72))
        let widest = max(120, (room - 34) * aspect)
        // As many 260 pt columns as fit, and at least two once two fit at 160 pt, so a small
        // window still shows small pictures.
        var count = max(1, Int((available + 20) / 280))
        if count < 2, available >= 160 * 2 + 20 { count = 2 }
        var width = (available - CGFloat(count - 1) * 20) / CGFloat(count)
        if width > widest {
            count = max(count, Int((available + 20) / (widest + 20)))
            width = min(widest, (available - CGFloat(count - 1) * 20) / CGFloat(count))
        }
        columns = count
        let height = width / aspect + 34
        // Cards held narrower than their columns would allow sit in the middle.
        let leading = 24 + max(0, (available - CGFloat(columns) * width - CGFloat(columns - 1) * 20) / 2)
        let pinnedRows = (sectionedPinned + columns - 1) / columns
        let sectioned = sectionedPinned > 0 && cards.count > sectionedPinned
        let header: CGFloat = sectioned ? 26 : 0
        func cardFrame(_ index: Int) -> NSRect {
            let inPinned = index < sectionedPinned
            let slot = inPinned ? index : index - sectionedPinned
            var y = 12 + header + CGFloat(slot / columns) * (height + 20)
            if !inPinned, sectionedPinned > 0 { y += CGFloat(pinnedRows) * (height + 20) + header }
            return NSRect(x: leading + CGFloat(slot % columns) * (width + 20), y: y, width: width, height: height)
        }
        pinnedHeader.isHidden = !sectioned
        spaceHeader.isHidden = !sectioned
        if sectioned {
            pinnedHeader.frame = NSRect(x: leading + 2, y: 12, width: max(0, available - 4), height: 18)
            spaceHeader.frame = NSRect(x: leading + 2, y: 12 + header + CGFloat(pinnedRows) * (height + 20),
                                       width: max(0, available - 4), height: 18)
        }
        let contentBottom = cards.indices.last.map { cardFrame($0).maxY } ?? 0
        // The last row scrolls clear of the bar (20 up, 40 tall) whenever it shows.
        let gridHeight = max(scroll.contentSize.height, contentBottom + (actionBar.isHidden ? 32 : 72))
        let size = NSSize(width: scroll.contentSize.width, height: gridHeight)
        let finishLayout = !preparingPresentation && Motion.crossFades(view)
            && (grid.frame.size != size || cards.enumerated().contains { index, card in card.frame != cardFrame(index) })
            ? Motion.captureLayout(of: grid) : {}
        defer { finishLayout() }
        if grid.frame.size != size { grid.setFrameSize(size) }
        for (index, card) in cards.enumerated() {
            let frame = cardFrame(index)
            guard card.frame != frame else { continue }
            let oldPosition = card.layer?.presentation()?.position ?? card.layer?.position
            let hadGeometry = card.frame.width > 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            card.frame = frame
            let finalPosition = card.layer?.position
            CATransaction.commit()
            // FLIP: final layout is committed once; CA owns only the temporary
            // displacement, so no document/grid layout runs on animation ticks.
            if !preparingPresentation, hadGeometry, Motion.animates(view),
               let layer = card.layer, let oldPosition, let finalPosition {
                setLayerValue(layer, "position.x", oldPosition.x)
                setLayerValue(layer, "position.y", oldPosition.y)
                Motion.move(layer, "position.x", to: finalPosition.x, Motion.chrome)
                Motion.move(layer, "position.y", to: finalPosition.y, Motion.chrome)
            }
        }
    }

    private func markHighlight() {
        // The ring shows only once the keyboard has moved or a search was typed: a click moves
        // the focus silently, and the selection shows by its badges (`mac-tab-selection` D3).
        for (index, card) in cards.enumerated() {
            card.keyboardHighlighted = index == highlightedIndex && keyboardFocusShown
        }
    }

    /// The arrows: the focus moves and selects only its card; with ⇧ the selection extends from
    /// the anchor (`mac-tab-selection` D4).
    func moveSelection(by delta: Int, extending: Bool = false) {
        guard !cards.isEmpty else { return }
        keyboardFocusShown = true
        highlightedIndex = max(0, min(cards.count - 1, highlightedIndex + delta))
        if delta != 0 || extending {
            if let id = cards[highlightedIndex].item?.id {
                if extending { selection.extend(to: id, in: shownOrder, selectable: isSelectable) }
                else { selection.click(id, selectable: isSelectable(id)) }
            } else if !extending {
                selection.clear()
            }
            applySelection(animated: true)
        }
        markHighlight()
        revealCard(cards[highlightedIndex])
        view.window?.makeFirstResponder(view)
    }

    /// Scrolls a card into view clear of the bar, which floats over the grid's bottom.
    private func revealCard(_ card: TabOverviewCard) {
        let frame = card.frame
        let below: CGFloat = actionBar.isHidden ? 8 : actionBar.frame.maxY + 12
        grid.scrollToVisible(NSRect(x: frame.minX - 8, y: frame.minY - 8, width: frame.width + 16, height: frame.height + 8 + below))
    }

    /// Up and down follow the laid-out rows, so they cross the section break into
    /// the same column instead of counting a fixed number of cards.
    func moveVertically(down: Bool, extending: Bool = false) {
        guard cards.indices.contains(highlightedIndex) else { return moveSelection(by: 0) }
        let current = cards[highlightedIndex].frame
        let candidates = cards.enumerated().filter { _, card in
            down ? card.frame.minY > current.minY + 1 : card.frame.minY < current.minY - 1
        }
        guard let rowY = (down ? candidates.map(\.element.frame.minY).min() : candidates.map(\.element.frame.minY).max()),
              let target = candidates.filter({ abs($0.element.frame.minY - rowY) < 1 })
                .min(by: { abs($0.element.frame.midX - current.midX) < abs($1.element.frame.midX - current.midX) })
        else { return }
        moveSelection(by: target.offset - highlightedIndex, extending: extending)
    }

    // MARK: Selection (`mac-tab-selection`)

    /// The selected tabs in Tab Overview's order: what the bar's actions take.
    var selectedIDs: [UUID] { selection.ordered(allItems.map(\.id)) }
    /// The shown cards' tabs, in order: ranges and Select All run through these.
    private var shownOrder: [UUID] { cards.compactMap(\.item?.id) }
    private func isSelectable(_ id: UUID) -> Bool { canSelect?(id) != false }
    /// Cards shown that can be selected.
    private var selectableShown: [UUID] { shownOrder.filter(isSelectable) }

    /// A click on a card (a plain mouse click opens its tab instead): plain
    /// selects only it; ⇧ or ⌘ adds or removes just that card, as in
    /// Finder's icon view. Ranges are the keyboard's (⇧-arrows). The keyboard goes to the grid, so Delete
    /// then closes the selection.
    func clickCard(_ id: UUID, modifiers: NSEvent.ModifierFlags = []) {
        guard isPresented, canInteract?() != false, let index = cards.firstIndex(where: { $0.item?.id == id }) else { return }
        if !modifiers.intersection([.command, .shift]).isEmpty {
            if isSelectable(id) { selection.toggle(id) }
        } else {
            selection.click(id, selectable: isSelectable(id))
        }
        highlightedIndex = index
        keyboardFocusShown = false
        takeKeyboard()
        applySelection(animated: true)
        markHighlight()
    }

    /// Space and the card's Select: add or remove one card.
    func toggleSelection(_ id: UUID) {
        guard isPresented, canInteract?() != false, cards.contains(where: { $0.item?.id == id }), isSelectable(id) else { return }
        selection.toggle(id)
        takeKeyboard()
        applySelection(animated: true)
    }

    /// ⌘A, ⌥A and the bar's Select All (or Select N Matches): every card shown that can be
    /// selected; the keyboard goes to the grid, keeping the search. From the mouse (the bar), the
    /// focus ring hides, as after a click.
    func selectAllShown(byMouse: Bool = false) {
        guard isPresented, canInteract?() != false else { return }
        let ids = selectableShown
        guard !ids.isEmpty else { NSSound.beep(); return }
        selection.selectAll(ids)
        if byMouse { hideFocusRing() }
        takeKeyboard()
        applySelection(animated: true)
    }

    func clearSelection(byMouse: Bool = false) {
        if byMouse { hideFocusRing() }
        guard !selection.isEmpty else { return }
        selection.clear()
        applySelection(animated: true)
    }

    /// A mouse selection moves the focus silently: the ring shows again once the keyboard acts,
    /// so a later Delete never closes a card the mouse didn't select.
    private func hideFocusRing() {
        guard keyboardFocusShown else { return }
        keyboardFocusShown = false
        markHighlight()
    }

    /// A mouse selection hands the keyboard to the grid (from Search Tabs too), so the next
    /// Delete closes the selection instead of editing the query.
    private func takeKeyboard() {
        guard let window = view.window, !actionBar.isNaming else { return }
        if window.firstResponder !== view { window.makeFirstResponder(view) }
    }

    /// Restored tabs come back selected, once their cards are shown.
    func selectRestored(_ ids: [UUID]) {
        pendingSelect = Set(ids)
        applyPendingSelect()
    }

    private func applyPendingSelect() {
        guard !pendingSelect.isEmpty else { return }
        let shown = selectableShown.filter(pendingSelect.contains)
        guard !shown.isEmpty else { return }
        pendingSelect.subtract(shown)
        selection.selectAll(shown)
        if let first = cards.firstIndex(where: { $0.item?.id == shown.first }) {
            highlightedIndex = first
            revealCard(cards[first])
        }
        applySelection(animated: true)
        markHighlight()
    }

    /// Restyles only the cards whose selection changed and the bar; never rebuilds the grid.
    private func applySelection(animated: Bool) {
        for card in cards {
            card.setInSelection(card.item.map { selection.contains($0.id) } ?? false, animated: animated)
        }
        updateActionBar()
    }

    /// After a rebuild or a search: nothing hidden stays selected, then the bar.
    private func refreshSelection() {
        selection.trim(to: shownOrder)
        applyPendingSelect()
        applySelection(animated: false)
    }

    /// The tabs a selection holds: a split's card counts each pane.
    private var selectedTabCount: Int {
        selection.selected.reduce(0) { $0 + (splits[$1]?.panes.count ?? 1) }
    }

    /// The bar: idle (Select All, or Select N Matches during a search), one card, or several.
    /// Hidden when nothing shown can be selected.
    private func updateActionBar() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let before = actionBar.mode
        let wasSize = actionBar.preferredSize
        actionBar.movesAllowed = canMoveSelection
        actionBar.update(cards: selection.count, tabs: selectedTabCount, matches: query.isEmpty ? nil : selectableShown.count,
                         onlyMatches: selectableShown.count == shownOrder.count)
        actionBar.canSplit = splitOfSelection != nil
        if actionBar.mode != before || actionBar.preferredSize != wasSize {
            if !actionBar.isHidden, actionBar.mode != before {
                Motion.crossFadeContents(of: actionBar, duration: Motion.crossFades(view) ? Motion.reduced : Motion.crossFade)
            }
            // A bar button that had the keyboard is about to hide: the keyboard goes to the grid.
            if let focused = view.window?.firstResponder as? NSView, focused.isDescendant(of: actionBar), !actionBar.isNaming {
                view.window?.makeFirstResponder(view)
            }
        }
        let wasHidden = actionBar.isHidden
        // While the window's toast shows, an idle bar steps aside: one capsule, one message.
        barShown = !selection.isEmpty || (!selectableShown.isEmpty && !toastShowing)
        setActionBarShown(barShown)
        // The grid lays out again only when the bar's size or presence changed: a selection
        // rectangle restyles many times a second.
        if actionBar.preferredSize != wasSize || actionBar.isHidden != wasHidden || actionBar.frame.width != actionBar.preferredSize.width {
            layoutGrid()
        }
        onBarChange?()
    }

    /// The bar's top above the overview's bottom while it shows: the window's toast sits above it.
    var barClearance: CGFloat { !barShown || !isPresented ? 0 : actionBar.frame.maxY + 10 }
    var onBarChange: (() -> Void)?
    /// The bar is wanted (it may still be fading).
    private var barShown = false
    /// The window's toast shows: the idle bar steps aside for it.
    var toastShowing = false {
        didSet { if toastShowing != oldValue, isPresented { updateActionBar() } }
    }

    /// Every selected card can move (none private, none a tile).
    private var canMoveSelection: Bool {
        let ids = selection.isEmpty ? selectableShown : Array(selection.selected)
        return !ids.isEmpty && ids.allSatisfy { canMove?($0) != false }
    }

    /// The bar rises 8 pt and grows from 0.96 as it fades in, and fades out as it leaves
    /// (`mac-controls` D3); under Reduce Motion it only fades.
    private func setActionBarShown(_ show: Bool) {
        let token = actionBarGeneration.next()
        guard let layer = actionBar.layer, Motion.animates(view) || Motion.crossFades(view) else {
            actionBar.isHidden = !show
            return
        }
        if show {
            guard actionBar.isHidden || layer.opacity < 1 else { return }
            let arriving = actionBar.isHidden
            if actionBar.isHidden {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = 0
                CATransaction.commit()
            }
            actionBar.isHidden = false
            // A bar already up (a dismiss reversed) only fades back, as the rest does.
            if arriving, Motion.animates(view) {
                layoutGrid()
                ChromeTokens.centerScalePivot(actionBar)
                let scale = ChromeTokens.previewStartScale
                let rise = CABasicAnimation(keyPath: "transform")
                // Start below its place: down is −y unless the overview is flipped.
                let below = (actionBar.superview?.isFlipped ?? false) ? ChromeTokens.Control.barRise : -ChromeTokens.Control.barRise
                rise.fromValue = CATransform3DTranslate(CATransform3DMakeScale(scale, scale, 1), 0, below, 0)
                rise.toValue = CATransform3DIdentity
                rise.duration = Motion.overlayIn
                rise.timingFunction = Motion.curve
                rise.preferredFrameRateRange = Motion.frameRate
                layer.add(rise, forKey: "rain.rise")
            }
            Motion.fade(layer, to: 1, duration: Motion.animates(view) ? Motion.overlayIn : Motion.reduced)
        } else {
            guard !actionBar.isHidden else { return }
            Motion.fade(layer, to: 0, duration: Motion.animates(view) ? Motion.overlayOut : Motion.reduced) { [weak self] in
                guard let self, self.actionBarGeneration.isCurrent(token) else { return }
                self.actionBar.isHidden = true
                self.actionBar.layer?.opacity = 1
            }
        }
    }

    /// A card's close (its ×, or the menu): that card's tab, with the window's toast.
    func close(_ id: UUID) { closeCards([id]) }

    /// Close (⌫, ⌘W, the bar): the selection; with nothing selected, the focus card while its
    /// ring shows, else a beep, so Delete never starts out aimed at the current tab.
    func closeSelection() {
        let ids = selectedIDs
        if !ids.isEmpty { return closeCards(ids) }
        guard cards.indices.contains(highlightedIndex), cards[highlightedIndex].keyboardHighlighted,
              let id = cards[highlightedIndex].item?.id else { NSSound.beep(); return }
        closeCards([id])
    }

    /// The focus moves to the card that takes the first closed card's place, and nothing stays
    /// selected; so ⌫⌫⌫ from the keyboard works through the tabs one by one.
    private func closeCards(_ ids: [UUID]) {
        guard isPresented, !closing, canInteract?() != false, !ids.isEmpty else { return }
        let closing = Set(ids)
        if let first = cards.firstIndex(where: { $0.item.map { closing.contains($0.id) } ?? false }) {
            pendingFocus = cards[first...].first { $0.item.map { !closing.contains($0.id) } ?? false }?.item?.id
            highlightedIndex = first
        }
        // Closing the selection empties it; a card's × keeps the rest selected.
        if Set(selection.selected) == closing { selection.clear() }
        else { selection.trim(to: shownOrder.filter { !closing.contains($0) }) }
        for id in ids {
            if zoomCardID == id { removeZoom() }
            snapshots.remove(id)
        }
        applySelection(animated: false)
        if let onCloseTabs { onCloseTabs(ids) } else { ids.forEach { onClose?($0) } }
    }

    /// Open (the bar, with one card selected): that card's tab.
    func openSelected() {
        guard let id = selectedIDs.first, let card = cards.first(where: { $0.item?.id == id }) else { NSSound.beep(); return }
        card.performClick(nil)
    }

    /// Move to Session from the bar's menu or ⌥M: the selection goes; Tab Overview stays.
    private func moveSelected(to key: SpaceKey) {
        guard isPresented, canInteract?() != false, !selection.isEmpty else { return }
        // The moved cards leave with the rebuild that follows; a move that fails keeps them selected.
        onMoveToSession?(selectedIDs, key)
    }

    func choose(_ id: UUID) {
        guard isPresented, canInteract?() != false,
              cards.contains(where: { $0.item?.id == id }) else { return }
        // Select once below a retained snapshot. The WebKit view is never scaled
        // or resized by the compositor transition.
        beginDismiss(chosenID: id) { [weak self] in self?.onChoose?(id) }
    }

    func dismiss() {
        guard isPresented else { return }
        beginDismiss(chosenID: nil)
    }

    /// `zoomFrom` starts the zoom somewhere other than the chosen card's picture (a drop's
    /// washed half), and `landsOnRestingPane` lands it where a new split's pane comes to rest.
    /// With no chosen card the zoom returns to the current tab, unless `zoomsIntoCurrent` is off
    /// (a new tab is about to replace it): then the overview only fades.
    private func beginDismiss(chosenID: UUID?, zoomFrom: NSRect? = nil, landsOnRestingPane: Bool = false,
                              zoomsIntoCurrent: Bool = true, selecting: (() -> Void)? = nil) {
        closing = true
        let token = presentationGeneration.next()
        let id = chosenID ?? (zoomsIntoCurrent ? cards.first(where: { $0.item?.isSelected == true })?.item?.id : nil)
        // Invalidate incompatible content even when the new target has no image.
        if zoomCardID != id || zoomFrom != nil { removeZoom() }
        let moves = Motion.animates(view)
        let fades = moves || Motion.crossFades(view)
        cards.forEach { $0.settleForZoom() }
        if moves, let id, zoomCardID != id || zoomLayer == nil,
           let card = cards.first(where: { $0.item?.id == id }), card.hasSnapshot,
           let item = card.item, let image = previewImage(for: item) {
            removeZoom()
            createZoom(image: image, id: id, frame: zoomFrom ?? card.convert(card.snapshotBounds, to: view), radius: ChromeTokens.radiusCard)
        }
        selecting?()
        // Choosing another tab may replace the host's active card. Resolve its
        // destination after that single model change.
        if let parent = view.superview {
            parent.layoutSubtreeIfNeeded()
            resolvePageClip(in: parent)
        }
        // The page changed under the overview: it is whole at once. Its own cross-fade would
        // let the previous page dissolve into the new one behind the overview as it leaves.
        if selecting != nil { pageClip?.layer?.removeAnimation(forKey: "rain.crossFade") }
        guard fades else { finishDismiss(token: token); return }
        // Entry may still be pending its first CA commit. Recover the unseen
        // starts before replacing animations, just as the command bar does.
        actionBar.layer?.removeAnimation(forKey: "rain.rise")
        for surface in [effect, dim, scroll, search, empty, actionBar] + cards.map({ $0 as NSView }) {
            guard let layer = surface.layer, layer.presentation() == nil,
                  let pending = layer.animation(forKey: "opacity") as? CABasicAnimation,
                  let from = pending.fromValue else { continue }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "opacity")
            layer.setValue(from, forKeyPath: "opacity")
            CATransaction.commit()
        }
        // While a snapshot grows back into the page, the backdrop leaves with it
        // (easing in, ending as the zoom lands) instead of exposing the live page
        // behind the snapshot halfway through.
        let zoomingOut = moves && zoomLayer != nil
        fadeChrome(to: 0, duration: Motion.crossFades(view) ? Motion.reduced : Motion.overlayOut, backdrop: !zoomingOut)
        if zoomingOut { fadeBackdropOut(duration: Motion.zoom.duration) }
        if moves, zoomLayer != nil {
            let landing = landsOnRestingPane ? restingPaneFrame?().map { view.convert($0, from: nil) } : nil
            moveZoom(to: landing ?? pageRectangle(), radius: pageRadius, token: token) { [weak self] in self?.finishDismiss(token: token) }
        } else if let layer = view.layer {
            Motion.fade(layer, to: 0, duration: Motion.crossFades(view) ? Motion.reduced : Motion.overlayOut) { [weak self] in
                self?.finishDismiss(token: token)
            }
        } else { finishDismiss(token: token) }
    }

    private func finishDismiss(token: Int) {
        guard presentationGeneration.isCurrent(token), closing else { return }
        let window = view.window
        let responder = window?.firstResponder as? NSView
        // AppKit's shared field editor may be hosted outside the search field.
        let ownsFocus = responder.map { $0 === view || $0.isDescendant(of: view) } == true
            || (responder != nil && search.currentEditor() === responder)
        view.superview?.setAccessibilityChildren(nil)
        if ownsFocus {
            if let old = priorResponder as? NSView, old.window === window { window?.makeFirstResponder(old) }
            else { window?.makeFirstResponder(nil) }
        }
        view.removeFromSuperview()
        priorResponder = nil
        pageClip = nil
        startPageImages.removeAll()
        removeZoom()
        setLayerValue(view.layer, "opacity", 1)
        setChromeOpacity(1)
        closing = false
        dragged = nil
        landing = nil
        grid.subviews.forEach { $0.removeFromSuperview() }
        retainedCards.values.forEach { $0.discardSnapshot() }
        cards.removeAll()
        grid.setAccessibilityChildren([])
        onPresentationChange?(false)
    }

    private func resolvePageClip(in parent: NSView) {
        // Use the existing public host/card seam, including the active split
        // pane's inset, without introducing a window-controller dependency.
        var responder: NSResponder? = parent.nextResponder
        while let current = responder {
            if let host = current as? SplitHostViewController {
                pageClip = host.activeCard.contentClipView
                return
            }
            responder = current.nextResponder
        }
    }

    private func findWebView(in root: NSView) -> WKWebView? {
        if let web = root as? WKWebView { return web }
        for child in root.subviews {
            if let web = findWebView(in: child) { return web }
        }
        return nil
    }

    private func pageRectangle() -> NSRect {
        guard let pageClip, pageClip.window === view.window else { return view.bounds }
        return pageClip.convert(pageClip.bounds, to: view)
    }

    private var pageRadius: CGFloat { pageClip?.layer?.cornerRadius ?? 0 }

    /// Cards take the page's shape (within reason), so the zoom between the page
    /// and its card is a plain scale rather than a crop that changes as it moves.
    private var previewAspect: CGFloat {
        // The whole page area, not one pane of a split: a split's card shows every pane.
        let page = pageAreaSize?().map { NSRect(origin: .zero, size: $0) } ?? pageRectangle()
        guard page.width > 1, page.height > 1 else { return 16 / 10 }
        return min(2.2, max(1.2, page.width / page.height))
    }

    private func createZoom(image: NSImage, id: UUID, frame: NSRect, radius: CGFloat) {
        let zoom = CALayer()
        zoom.name = "rain.overview.zoom"
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            zoom.backgroundColor = (pageBackground?(id) ?? .windowBackgroundColor).cgColor
        }
        zoom.cornerRadius = radius
        zoom.cornerCurve = .continuous
        zoom.masksToBounds = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoom.frame = frame
        view.layer?.addSublayer(zoom)
        CATransaction.commit()
        zoomLayer = zoom
        zoomCardID = id
        updateZoomImage(image, in: zoom)
    }

    private func updateZoomImage(_ image: NSImage, in zoom: CALayer) {
        guard zoomImage !== image,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        zoomImage = image
        let old = zoom.sublayers ?? []
        let plane = CALayer()
        plane.contents = cgImage
        plane.contentsGravity = .resize
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        plane.frame = OverviewImageFill.frame(for: image.size, in: zoom.bounds.size, flipped: false)
        zoom.addSublayer(plane)
        if let previous = old.last, let geometry = previous.animation(forKey: "rain.overview.imageGeometry") {
            plane.add(geometry, forKey: "rain.overview.imageGeometry")
        }
        plane.opacity = old.isEmpty ? 1 : 0
        CATransaction.commit()
        guard !old.isEmpty else { return }
        let duration = Motion.crossFades(view) ? Motion.reduced : (Motion.animates(view) ? Motion.crossFade : 0)
        Motion.fade(plane, to: 1, duration: duration)
        for previous in old {
            Motion.fade(previous, to: 0, duration: duration) { [weak previous] in previous?.removeFromSuperlayer() }
        }
    }

    private func moveZoom(to frame: NSRect, radius: CGFloat, token: Int, completion: @escaping () -> Void) {
        guard let zoomLayer else { completion(); return }
        // A single group makes completion wait for every axis, including a
        // reversal where one coordinate already equals its final value.
        let targets: [(String, CGFloat)] = [
            ("position.x", frame.midX), ("position.y", frame.midY),
            ("bounds.size.width", frame.width), ("bounds.size.height", frame.height),
            ("cornerRadius", radius)
        ]
        let animations = targets.compactMap { keyPath, target -> CASpringAnimation? in
            // Before the first render commit there is no presentation layer.
            // A same-frame reversal starts at the pending spring's start, not
            // its already-written model destination.
            let pending = (zoomLayer.animation(forKey: "rain.overview.geometry") as? CAAnimationGroup)?.animations
            let pendingStart = (pending?.first { ($0 as? CAPropertyAnimation)?.keyPath == keyPath } as? CASpringAnimation)?.fromValue as? NSNumber
            let from = zoomLayer.presentation() == nil ? pendingStart.map { CGFloat($0.doubleValue) }
                ?? Motion.current(zoomLayer, keyPath) : Motion.current(zoomLayer, keyPath)
            return abs(from - target) > 0.001 ? Motion.spring(keyPath, from: from, to: target, Motion.zoom) : nil
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (keyPath, target) in targets { zoomLayer.setValue(target, forKeyPath: keyPath) }
        let start = CACurrentMediaTime()
        for plane in zoomLayer.sublayers ?? [] {
            // Each end fills the zoom with the same top-aligned crop as the card, and
            // springs sharing one curve keep every frame between them filled too.
            let fill = OverviewImageFill.frame(for: imageSize(of: plane) ?? frame.size, in: frame.size, flipped: false)
            let planeTargets: [(String, CGFloat)] = [
                ("position.x", fill.midX), ("position.y", fill.midY),
                ("bounds.size.width", fill.width), ("bounds.size.height", fill.height)
            ]
            let pending = (plane.animation(forKey: "rain.overview.imageGeometry") as? CAAnimationGroup)?.animations
            let springs = planeTargets.compactMap { keyPath, target -> CASpringAnimation? in
                let pendingStart = (pending?.first { ($0 as? CAPropertyAnimation)?.keyPath == keyPath } as? CASpringAnimation)?.fromValue as? NSNumber
                let from = plane.presentation() == nil ? pendingStart.map { CGFloat($0.doubleValue) } ?? Motion.current(plane, keyPath) : Motion.current(plane, keyPath)
                return abs(from - target) > 0.001 ? Motion.spring(keyPath, from: from, to: target, Motion.zoom) : nil
            }
            for (keyPath, target) in planeTargets { plane.setValue(target, forKeyPath: keyPath) }
            guard !springs.isEmpty else {
                plane.removeAnimation(forKey: "rain.overview.imageGeometry")
                continue
            }
            let group = CAAnimationGroup()
            group.animations = springs
            group.beginTime = plane.convertTime(start, from: nil)
            group.duration = springs.map(\.duration).max() ?? 0
            group.preferredFrameRateRange = Motion.frameRate
            plane.add(group, forKey: "rain.overview.imageGeometry")
        }
        if !animations.isEmpty {
            let group = CAAnimationGroup()
            group.beginTime = zoomLayer.convertTime(start, from: nil)
            group.animations = animations
            group.duration = animations.map(\.duration).max() ?? 0
            group.preferredFrameRateRange = Motion.frameRate
            // Lifecycle belongs to this geometry animation, not a transaction
            // that also enrolls replaceable image-plane animations.
            // A same-frame reversal invalidates the old
            // delegate before its cancellation callback can detach the overlay.
            group.delegate = OverviewZoomCompletion(completion: Motion.completion(after: group.duration, token: token,
                isCurrent: { [weak self] in self?.presentationGeneration.isCurrent($0) == true }, run: completion))
            zoomLayer.add(group, forKey: "rain.overview.geometry")
        } else {
            zoomLayer.removeAnimation(forKey: "rain.overview.geometry")
        }
        CATransaction.commit()
        if animations.isEmpty, presentationGeneration.isCurrent(token) {
            // No animation exists to deliver a completion at this target.
            completion()
        }
    }

    private func imageSize(of plane: CALayer) -> CGSize? {
        guard let contents = plane.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        let image = contents as! CGImage
        return CGSize(width: image.width, height: image.height)
    }

    private func removeZoom() {
        zoomLayer?.removeAllAnimations()
        zoomLayer?.removeFromSuperlayer()
        zoomLayer = nil
        zoomCardID = nil
        zoomImage = nil
    }

    private func setLayerValue(_ layer: CALayer?, _ keyPath: String, _ value: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.setValue(value, forKeyPath: keyPath)
        CATransaction.commit()
    }

    private func setChromeOpacity(_ value: CGFloat) {
        for child in [effect, dim, scroll, search, empty, actionBar] { setLayerValue(child.layer, "opacity", value) }
    }

    private func fadeChrome(to value: Float, duration: TimeInterval, backdrop: Bool = true) {
        guard Motion.animates(view) || Motion.crossFades(view) else { setChromeOpacity(CGFloat(value)); return }
        // An exit that had no cached image fades the whole root. Reverse that
        // root fade too, before restoring its individual chrome layers.
        if value == 1, let layer = view.layer { Motion.fade(layer, to: 1, duration: duration) }
        for child in (backdrop ? [effect, dim] : []) + [scroll, search, empty, actionBar] {
            if let layer = child.layer { Motion.fade(layer, to: value, duration: duration) }
        }
    }

    private func fadeBackdropOut(duration: TimeInterval) {
        for child in [effect, dim] {
            guard let layer = child.layer else { continue }
            let from = Float(Motion.current(layer, "opacity"))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.opacity = 0
            if from > 0.001 {
                // Same key as Motion.fade, so a reopening replaces it from the screen value.
                let animation = CABasicAnimation(keyPath: "opacity")
                animation.fromValue = from
                animation.toValue = 0
                animation.duration = duration
                animation.timingFunction = CAMediaTimingFunction(name: .easeIn)
                animation.preferredFrameRateRange = Motion.frameRate
                layer.add(animation, forKey: "opacity")
            }
            CATransaction.commit()
        }
    }

    func handleKey(_ event: NSEvent) -> Bool {
        // A held surface key acts once; its repeats never reach the page once the overview closes.
        if event.type == .keyDown {
            if event.isARepeat, event.keyCode == heldSurfaceKey { return true }
            if !event.isARepeat { heldSurfaceKey = nil }
        }
        guard isPresented, event.type == .keyDown, !fieldElsewhereHasKeyboard else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let command = flags.contains(.command)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let composing = SurfaceKeys.isComposing(in: view.window)
        // Naming a new session: the field gets every key; Escape goes back to the bar. A held
        // ⌥S that opened the field doesn't type "ßßß" into it.
        if actionBar.isNaming {
            if event.isARepeat, SurfaceKeys.newSession.matches(event) { return true }
            guard event.keyCode == 53, !composing else { return false }
            actionBar.endNaming()
            layoutGrid()
            return true
        }
        if handleSurfaceKey(event) { return true }
        // Escape clears the selection first, as the bar's "Clear esc" says, then the search, then
        // closes. An input method's Escape cancels its composition.
        if event.keyCode == 53, !composing {
            if !selection.isEmpty { clearSelection() }
            else if !search.stringValue.isEmpty { setQuery("") }
            else { dismiss() }
            return true
        }
        // A bar button with keyboard focus keeps Space, Return and Tab.
        if let focused = view.window?.firstResponder as? NSControl, focused.isDescendant(of: actionBar) { return false }
        if command, key == "f" { view.window?.makeFirstResponder(search); return true }
        let editing = search.currentEditor().map { view.window?.firstResponder === $0 } == true
        if editing {
            if flags.isEmpty, event.keyCode == 125 || event.keyCode == 48 {
                moveSelection(by: 0)
                return true
            }
            // Keep the field editor's complete editing vocabulary intact (⌘A, ⌘Z and Delete
            // included). Avoid forwarding Close Tab to the browser menu while editing Search.
            if command, key == "w" {
                if !selection.isEmpty, !event.isARepeat { closeSelection() }
                return true
            }
            return false
        }
        // A held close key closes once: a repeat never walks on through the tabs.
        if command, key == "w" {
            if !event.isARepeat { closeSelection() }
            return true
        }
        // ⌘A selects every card shown; ⌘Z restores the last close while its toast shows. By the
        // letter the layout types, as the menus match them; by key position only on a layout
        // that types no Latin letters (`mac-tab-selection` D4).
        if flags == .command, Self.commandLetter(event, "a", keyCode: 0) { selectAllShown(); return true }
        if flags == .command, Self.commandLetter(event, "z", keyCode: 6) {
            if !event.isARepeat, onUndo?() != true { NSSound.beep() }
            return true
        }
        // Space adds or removes the focus card while no bar button has keyboard focus.
        if event.keyCode == 49, flags.isEmpty, ownsKeyboard(barControls: false) {
            if cards.indices.contains(highlightedIndex), let id = cards[highlightedIndex].item?.id, isSelectable(id) {
                keyboardFocusShown = true
                toggleSelection(id)
                markHighlight()
            } else {
                NSSound.beep()
            }
            return true
        }
        let extending = flags == .shift
        if [123, 124].contains(event.keyCode), flags.isEmpty || extending {
            moveSelection(by: event.keyCode == 123 ? -1 : 1, extending: extending)
            return true
        }
        if [125, 126].contains(event.keyCode), flags.isEmpty || extending {
            moveVertically(down: event.keyCode == 125, extending: extending)
            return true
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if cards.indices.contains(highlightedIndex) { cards[highlightedIndex].performClick(nil) }
            return true
        }
        // Delete, Forward Delete and ⌘⌫ close the selection, once per press.
        if event.keyCode == 51 || event.keyCode == 117, flags.isEmpty || flags == .command {
            if !event.isARepeat { closeSelection() }
            return true
        }
        if !command, !event.modifierFlags.contains(.control),
           let chars = event.characters, chars.unicodeScalars.contains(where: { !CharacterSet.controlCharacters.contains($0) }) {
            view.window?.makeFirstResponder(search)
            search.currentEditor()?.insertText(chars)
            return true
        }
        return false
    }

    /// ⌘ and a letter: the character the layout types, or the key's position when the layout
    /// types no Latin letter there.
    private static func commandLetter(_ event: NSEvent, _ letter: String, keyCode: UInt16) -> Bool {
        guard let base = event.charactersIgnoringModifiers?.lowercased(), !base.isEmpty else { return false }
        if base.unicodeScalars.allSatisfy(\.isASCII) { return base == letter }
        return event.keyCode == keyCode
    }

    /// A text field outside the overview (a sidebar rename) has the keyboard: every key is
    /// its own, so typing, Delete and Escape don't reach Search Tabs or the cards.
    private var fieldElsewhereHasKeyboard: Bool {
        guard let text = view.window?.firstResponder as? NSTextView else { return false }
        if let editor = search.currentEditor(), text === editor { return false }
        return !text.isDescendant(of: view)
    }

    /// The overview has the keyboard: nothing else in the window is focused, or the overview
    /// itself, a card, or Search Tabs is. A field elsewhere in the window (a sidebar rename)
    /// keeps its keys. `barControls` lets a focused bar button count too; Space doesn't, so
    /// Space still presses a focused button.
    private func ownsKeyboard(barControls: Bool) -> Bool {
        guard let window = view.window, let responder = window.firstResponder else { return false }
        if responder === window { return true }
        if let editor = search.currentEditor(), responder === editor { return true }
        guard let focused = responder as? NSView, focused.isDescendant(of: view) else { return false }
        return barControls || !focused.isDescendant(of: actionBar)
    }

    /// The overview's ⌥-letters (`mac-controls` D6, `mac-tab-selection` D4), taken before Search
    /// Tabs so it types nothing. Each is claimed only while its action applies, so otherwise the
    /// key types as usual (with nothing selected, ⌥S types "ß"); a held key acts once. Never
    /// while an input method composes or another field in the window has the keyboard.
    private func handleSurfaceKey(_ event: NSEvent) -> Bool {
        guard canInteract?() != false, !SurfaceKeys.isComposing(in: view.window),
              ownsKeyboard(barControls: true) else { return false }
        let action: (() -> Void)?
        if SurfaceKeys.selectAll.matches(event) {
            // Claimed while a shown card can be selected, so a second ⌥A (or a held one)
            // doesn't type "å" once everything is selected.
            action = selectableShown.isEmpty ? nil : { [weak self] in self?.selectAllShown() }
        } else if !selection.isEmpty, actionBar.movesAllowed, SurfaceKeys.newSession.matches(event) {
            action = { [weak self] in
                self?.actionBar.beginNaming()
                self?.layoutGrid()
            }
        } else if !selection.isEmpty, actionBar.canMove, SurfaceKeys.moveToSession.matches(event) {
            action = { [weak self] in self?.actionBar.showMoveMenu() }
        } else if splitOfSelection != nil, SurfaceKeys.splitView.matches(event) {
            action = { [weak self] in self?.splitSelected() }
        } else {
            action = nil
        }
        guard let action else { return false }
        if !event.isARepeat {
            heldSurfaceKey = event.keyCode
            action()
        }
        return true
    }

    // MARK: Split (`mac-tab-overview`)

    /// The overview's one way to split: a drop, Split View, a card's actions and the tests. The
    /// tabs must still be able to share a split, or nothing changes and the overview stays.
    @discardableResult
    func split(_ ids: [UUID], layout: Session2Split.Layout, active: UUID, zoomFrom: NSRect? = nil) -> Bool {
        guard isPresented, canInteract?() != false, ids.contains(active), canSplit?(ids) == true else {
            NSSound.beep()
            return false
        }
        beginDismiss(chosenID: active, zoomFrom: zoomFrom, landsOnRestingPane: true) { [weak self] in
            guard let self, self.onSplit?(ids, layout, active) != true else { return }
            // The window refused after all: the overview still closes, without zooming a
            // picture into a page that didn't change.
            NSSound.beep()
            self.removeZoom()
        }
        return true
    }

    /// A tab dropped on a card's half: the two side by side, the dropped tab on that side and active.
    @discardableResult
    func dropTab(_ id: UUID, on target: UUID, leading: Bool) -> Bool {
        let from = cards.first { $0.item?.id == target }.map { $0.convert($0.dropFrame(leading: leading), to: view) }
        return split(leading ? [id, target] : [target, id], layout: .sideBySide, active: id, zoomFrom: from)
    }

    /// The picks as a split, in overview order: two or three side by side, four as New Pane
    /// would lay them out; the highlighted card's tab active when picked, else the first pick.
    private var splitOfSelection: (ids: [UUID], layout: Session2Split.Layout, active: UUID)? {
        guard (2...4).contains(selection.count) else { return nil }
        let ordered = selectedIDs
        guard ordered.count == selection.count, canSplit?(ordered) == true else { return nil }
        let layout: Session2Split.Layout = ordered.count <= 3 ? .sideBySide
            : Session2Split.bestFit(paneCount: ordered.count, current: nil, in: isViewLoaded ? view.bounds.size : .zero)
        let highlighted = cards.indices.contains(highlightedIndex) ? cards[highlightedIndex].item?.id : nil
        let active = highlighted.flatMap { ordered.contains($0) ? $0 : nil } ?? ordered[0]
        return (ordered, layout, active)
    }

    /// Split View (⌥V) in the picked-tabs bar.
    func splitSelected() {
        guard let plan = splitOfSelection else { NSSound.beep(); return }
        split(plan.ids, layout: plan.layout, active: plan.active)
    }

    /// A card's VoiceOver actions and context menu.
    private func cardActions(for id: UUID) -> [(title: String, run: () -> Void)] {
        guard isPresented, canInteract?() != false else { return [] }
        var list: [(title: String, run: () -> Void)] = []
        list.append(("Open", { [weak self] in self?.choose(id) }))
        if let current = allItems.first(where: \.isSelected)?.id, current != id, canSplit?([id, current]) == true {
            list.append(("Open Left of Current Tab", { [weak self] in _ = self?.split([id, current], layout: .sideBySide, active: id) }))
            list.append(("Open Right of Current Tab", { [weak self] in _ = self?.split([current, id], layout: .sideBySide, active: id) }))
        }
        if isSelectable(id) {
            list.append((selection.contains(id) ? "Deselect" : "Select", { [weak self] in self?.toggleSelection(id) }))
        }
        // On a card in a multi-selection, Close acts on the whole selection (the sidebar's way).
        if selection.count > 1, selection.contains(id) {
            list.append(("Close \(selectedTabCount) Tabs", { [weak self] in self?.closeSelection() }))
        } else {
            list.append(("Close Tab", { [weak self] in self?.close(id) }))
        }
        return list
    }

    // MARK: Rectangle (`mac-tab-selection` D3)

    /// A press on empty space. A click clears the selection (⇧ or ⌘ keep it); a drag of 3 pt
    /// draws a rectangle that selects every card it touches: plain replaces the selection, ⇧
    /// adds to the selection the press started with, ⌘ toggles against it. Near the grid's top
    /// or bottom edge, or past it, the grid scrolls. Escape puts the starting selection back.
    func trackRectangle(from event: NSEvent) {
        guard isPresented, canInteract?() != false, let window = view.window else { return }
        takeKeyboard()
        hideFocusRing()
        let modifiers = event.modifierFlags.intersection([.shift, .command])
        let mode: OverviewSelection.RectangleMode = modifiers.contains(.command) ? .toggle
            : modifiers.contains(.shift) ? .add : .replace
        let start = selection.selected
        let origin = grid.convert(event.locationInWindow, from: nil)
        var pointer = event.locationInWindow
        var drawing = false
        NSEvent.startPeriodicEvents(afterDelay: 0.05, withPeriod: 0.05)
        defer {
            NSEvent.stopPeriodicEvents()
            endRectangle()
        }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .periodic, .keyDown]) {
            switch next.type {
            case .leftMouseUp:
                if !drawing, modifiers.isEmpty { clearSelection() }
                return
            case .keyDown where next.keyCode == 53:
                selection.rectangle(hits: [], start: start, mode: .add)
                applySelection(animated: false)
                return
            case .keyDown:
                continue
            case .periodic:
                guard drawing else { continue }
                autoscroll(window: pointer)
            default:
                pointer = next.locationInWindow
            }
            let point = grid.convert(pointer, from: nil)
            if !drawing, hypot(point.x - origin.x, point.y - origin.y) < 3 { continue }
            drawing = true
            let rect = NSRect(x: min(origin.x, point.x), y: min(origin.y, point.y),
                              width: abs(point.x - origin.x), height: abs(point.y - origin.y))
            showRectangle(rect)
            var hits = Set<UUID>()
            for card in cards {
                guard let id = card.item?.id, isSelectable(id), card.frame.intersects(rect) else { continue }
                hits.insert(id)
            }
            let before = selection.selected
            selection.rectangle(hits: hits, start: start, mode: mode)
            if selection.selected != before { applySelection(animated: false) }
        }
    }

    /// The rectangle: a faint ink fill with a hairline edge, above the cards (D8).
    private func showRectangle(_ rect: NSRect) {
        let shape = rectangle ?? {
            let made = OverviewRectangleView()
            grid.addSubview(made)
            rectangle = made
            return made
        }()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = rect
        CATransaction.commit()
    }

    private func endRectangle() {
        guard let shape = rectangle else { return }
        rectangle = nil
        guard let layer = shape.layer, Motion.animates(view) || Motion.crossFades(view) else {
            shape.removeFromSuperview()
            return
        }
        Motion.fade(layer, to: 0, duration: Motion.feedback) { [weak shape] in shape?.removeFromSuperview() }
    }

    /// Within 44 pt of the grid's top or bottom, or past it, the grid scrolls 4–18 pt a tick.
    private func autoscroll(window point: NSPoint) {
        let local = scroll.convert(point, from: nil)
        let visible = scroll.bounds
        let zone: CGFloat = 44
        let fromTop = scroll.isFlipped ? local.y - visible.minY : visible.maxY - local.y
        let fromBottom = scroll.isFlipped ? visible.maxY - local.y : local.y - visible.minY
        var delta: CGFloat = 0
        if fromTop < zone { delta = -(4 + 14 * min(1, (zone - fromTop) / zone)) }
        else if fromBottom < zone { delta = 4 + 14 * min(1, (zone - fromBottom) / zone) }
        guard delta != 0 else { return }
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        origin.y = min(max(0, grid.frame.height - clip.bounds.height), max(0, origin.y + delta))
        guard origin.y != clip.bounds.origin.y else { return }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }

    // MARK: Drag

    private func beginCardDrag(_ id: UUID) {
        draggingFromCard = true
        dragged = id
        landing = nil
        landingFeedback.reset()
        applyDragRoles()
    }

    private func endCardDrag() {
        draggingFromCard = false
        // A drop already closing the overview leaves its cards as they are; they reset when it ends.
        if closing { dragged = nil; landing = nil; return }
        clearDrag()
    }

    private func clearDrag() {
        dragged = nil
        setLanding(nil)
        applyDragRoles()
    }

    /// The overview's root takes every tab drag over it, so a drop between cards never reaches
    /// the page beneath; only a card it can split with accepts one.
    private func handleDrag(_ info: NSDraggingInfo?, phase: OverviewRoot.DragPhase) -> NSDragOperation {
        let id = info?.draggingPasteboard.string(forType: TabDrag.pasteboardType).flatMap(UUID.init(uuidString:))
        guard isPresented, canInteract?() != false, let id, let info else {
            if !draggingFromCard, dragged != nil { clearDrag() } else { setLanding(nil) }
            return []
        }
        switch phase {
        case .update:
            if dragged != id {
                dragged = id
                landingFeedback.reset()
                applyDragRoles()
            }
            autoscroll(info)
            updateLanding(at: grid.convert(info.draggingLocation, from: nil), dragged: id)
            return landing == nil ? [] : .move
        case .exit, .end:
            if draggingFromCard { setLanding(nil) } else { clearDrag() }
            return []
        case .perform:
            let target = landing
            setLanding(nil)
            let dropped = target.map { dropTab(id, on: $0.target, leading: $0.leading) } ?? false
            if !draggingFromCard, !dropped { clearDrag() }
            return dropped ? .move : []
        }
    }

    /// The card under the pointer, if the dragged tab can split with it, and the half it would
    /// land on: the pointer against the card's middle, holding the side shown for 8 pt.
    private func updateLanding(at point: NSPoint, dragged id: UUID) {
        var next: Landing?
        if let card = cards.first(where: { $0.item != nil && $0.frame.contains(point) }), let target = card.item?.id,
           target != id, canSplit?([id, target]) == true {
            let x = card.convert(point, from: grid).x
            let middle = card.bounds.midX
            var leading = x < middle
            if let landing, landing.target == target {
                leading = landing.leading ? x < middle + 8 : x < middle - 8
            }
            next = Landing(target: target, leading: leading)
        }
        // A tick when the landing moves to another card or side (`mac-trackpad-feedback`).
        if landingFeedback.update(next), next != nil { TrackpadFeedback.play(.alignment) }
        setLanding(next.map { ($0.target, $0.leading) })
    }

    private func setLanding(_ new: (target: UUID, leading: Bool)?) {
        let changed = new?.target != landing?.target || new?.leading != landing?.leading
        guard changed else { return }
        landing = new
        for card in cards {
            guard let id = card.item?.id else { continue }
            card.dropSide = id == new?.target ? new?.leading : nil
        }
        applyDragRoles()
    }

    /// While a tab is dragged over the overview: its card is the source, the card it would land
    /// on the target, and cards it can't split with dimmed.
    private func applyDragRoles() {
        for card in cards {
            guard let dragged else { card.dragRole = .none; continue }
            guard let id = card.item?.id else { card.dragRole = .other; continue }
            if id == dragged { card.dragRole = .source }
            else if landing?.target == id { card.dragRole = .target }
            else if canSplit?([dragged, id]) == true { card.dragRole = .none }
            else { card.dragRole = .other }
        }
    }

    /// Within 44 pt of the grid's top or bottom, the grid scrolls 4–18 pt per update by depth.
    private func autoscroll(_ info: NSDraggingInfo) {
        let point = scroll.convert(info.draggingLocation, from: nil)
        let visible = scroll.bounds
        let zone: CGFloat = 44
        let fromTop = scroll.isFlipped ? point.y - visible.minY : visible.maxY - point.y
        let fromBottom = scroll.isFlipped ? visible.maxY - point.y : point.y - visible.minY
        var delta: CGFloat = 0
        if fromTop >= 0, fromTop < zone { delta = -(4 + 14 * (1 - fromTop / zone)) }
        else if fromBottom >= 0, fromBottom < zone { delta = 4 + 14 * (1 - fromBottom / zone) }
        guard delta != 0 else { return }
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        let limit = max(0, grid.frame.height - clip.bounds.height)
        origin.y = min(limit, max(0, origin.y + delta))
        guard origin.y != clip.bounds.origin.y else { return }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
    }

    func shutdown() {
        // Shutdown/privacy teardown is synchronous even during an animated exit.
        _ = presentationGeneration.next()
        if isAttached {
            closing = true
            finishDismiss(token: presentationGeneration.next())
        }
        retainedCards.values.forEach { $0.discardSnapshot(); $0.removeFromSuperview() }
        retainedCards.removeAll()
        startPageImages.removeAll()
        newTabCard = nil
        snapshots.purge()
        allItems.removeAll()
        displayedItems.removeAll()
        if isViewLoaded { search.stringValue = "" }
    }
    deinit {
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
    }
}

/// CA retains the delegate with the animation; consume the callback once even
/// when removing a zoom interrupts it. Presentation tokens decide who may finish.
@MainActor
private final class OverviewZoomCompletion: NSObject, @preconcurrency CAAnimationDelegate {
    private var completion: (() -> Void)?

    init(completion: @escaping () -> Void) {
        self.completion = completion
        super.init()
    }

    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        let callback = completion
        completion = nil
        callback?()
    }
}

private final class OverviewCanvas: NSView {
    override var isFlipped: Bool { true }
    var onLayout: (() -> Void)?
    /// A press on empty space: a click clears the selection, a drag draws a rectangle.
    var onPress: ((NSEvent) -> Void)?
    override func layout() { super.layout(); onLayout?() }
    override func mouseDown(with event: NSEvent) {
        guard let onPress else { return super.mouseDown(with: event) }
        onPress(event)
    }
}

private final class OverviewRoot: NSView {
    enum DragPhase { case update, exit, perform, end }
    var onDrag: ((NSDraggingInfo?, DragPhase) -> NSDragOperation)?
    var onAppearanceChange: (() -> Void)?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([TabDrag.pasteboardType])
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Created in code") }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { onDrag?(sender, .update) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { onDrag?(sender, .update) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { _ = onDrag?(sender, .exit) }
    override func draggingEnded(_ sender: NSDraggingInfo) { _ = onDrag?(sender, .end) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { onDrag?(sender, .perform) == .move }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); onAppearanceChange?() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); onAppearanceChange?() }
    var onEscape: (() -> Void)?
    var onPinchOut: (() -> Void)?
    var onLayout: (() -> Void)?
    private var magnification: CGFloat = 0
    private var feedback = FeedbackRegion<Bool>()
    override var acceptsFirstResponder: Bool { true }
    override func layout() { super.layout(); onLayout?() }
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    /// Tab Overview owns the cursor over its whole area: an arrow, except where its own views
    /// (Search Tabs) set theirs. The page beneath never sets it.
    private var cursorArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorArea { removeTrackingArea(cursorArea) }
        let area = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        cursorArea = area
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func magnify(with event: NSEvent) {
        if event.phase == .began { magnification = 0; feedback.reset() }
        magnification += event.magnification
        if event.phase == .began || event.phase == .changed, feedback.update(magnification > 0.15) {
            TrackpadFeedback.play(.threshold)
        }
        if event.phase == .ended {
            if magnification > 0.15 { onPinchOut?() }
            magnification = 0
            feedback.reset()
        } else if event.phase == .cancelled { magnification = 0; feedback.reset() }
    }
}
