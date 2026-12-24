// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Quartz
import SwiftUI

@MainActor
final class LibraryViewController: NSViewController, NSCollectionViewDelegate, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    let state: LibraryState
    let strip: LibraryStrip
    let collectionView = LibraryCollectionView()
    private(set) var groups: [LibraryGroup] = []
    private(set) var errorMessage: String?
    private(set) var presentationCount = 0
    private weak var host: (any LibraryHost)?
    private let sources: [LibrarySection: any LibrarySectionSource]
    private let library: BrowserLibraryController
    private let favicons: SidebarFaviconStore
    private let ownsFavicons: Bool
    private var needsImageRefresh = false
    private let thumbnails = LibraryThumbnailStore()
    private let copyAddress: (String) -> Void
    private let canInteract: () -> Bool
    private let presentPreview: ((LibraryViewController) -> Void)?
    private let scroll = NSScrollView()
    private let notice = NSTextField(labelWithString: "")
    private var empty: NSView?
    private var dataSource: NSCollectionViewDiffableDataSource<String, UUID>!
    private var observation: LibrarySourceObservation?
    private var profileObservation: LibrarySourceObservation?
    private var refreshTask: Task<Void, Never>?
    private var refreshID = UUID()
    private var refreshPending = false
    private var loadID = UUID()
    private var mutation: UUID?
    private var mutating: Bool { mutation != nil }
    private var items: [UUID: LibraryItem] = [:]
    private var previewAccess: [LibraryFileAccess] = []
    private var dragIDs: [UUID] = []
    /// The current section has finished its first load: until then "nothing" isn't known yet.
    private var loadedSection = false
    private let serversModel = LocalServersGridModel()
    private var serversGrid: NSView?
    private var serversIconListener: UUID?
    /// Tab Activity's view while that section shows (mac-tab-activity D1); nil otherwise.
    private(set) var activity: TabActivityContainer?
    private let makeActivityModel: (() -> TabActivityModel?)?
    private var dragRequest: LibraryRequest?
    private static let dragType = NSPasteboard.PasteboardType("software.hehe.rain.library.bookmark")

    init(state: LibraryState, library: BrowserLibraryController, downloads: DownloadsSource,
         servers: LocalServersSource? = nil, host: any LibraryHost, favicons: SidebarFaviconStore? = nil,
         activity: (() -> TabActivityModel?)? = nil,
         canInteract: @escaping () -> Bool = { true },
         presentPreview: ((LibraryViewController) -> Void)? = nil,
         copyAddress: @escaping (String) -> Void = {
             NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string)
         }) {
        self.state = state; self.library = library; self.host = host
        self.presentPreview = presentPreview
        makeActivityModel = activity
        ownsFavicons = favicons == nil
        self.favicons = favicons ?? SidebarFaviconStore(); self.canInteract = canInteract; self.copyAddress = copyAddress
        sources = [.history: HistorySource(library: library), .bookmarks: BookmarksSource(library: library),
                   .readingList: ReadingListSource(library: library), .downloads: downloads,
                   .servers: servers ?? LocalServersSource(library: library)]
        strip = LibraryStrip(state: state)
        super.init(nibName: nil, bundle: nil)
        // Local Servers refresh only while this Library can be seen.
        (sources[.servers] as? LocalServersSource)?.isShown = { [weak self] in
            self?.view.window?.occlusionState.contains(.visible) == true
        }
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }

    override func loadView() {
        let root = LibraryRootView(frame: NSRect(x: 0, y: 0, width: 800, height: 560))
        root.owner = self
        view = root
        for child in [strip, scroll, notice] { child.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(child) }
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: view.topAnchor), strip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: view.trailingAnchor), strip.heightAnchor.constraint(equalToConstant: ChromeTokens.Arc.strip + 1),
            scroll.topAnchor.constraint(equalTo: strip.bottomAnchor), scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            notice.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: ChromeTokens.Arc.libraryMargin),
            notice.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -ChromeTokens.Arc.libraryMargin),
            notice.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)
        ])
        notice.font = .systemFont(ofSize: 11); notice.textColor = .secondaryLabelColor; notice.isHidden = true
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = true; collectionView.allowsMultipleSelection = true
        collectionView.delegate = self; collectionView.owner = self
        // Leave AppKit's legacy grid before registering with the modern reuse machinery.
        installLayout()
        collectionView.register(LibraryCardItem.self, forItemWithIdentifier: .init("card"))
        collectionView.register(LibraryListItem.self, forItemWithIdentifier: .init("list"))
        collectionView.register(LibraryDayHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader, withIdentifier: .init("day"))
        collectionView.registerForDraggedTypes([Self.dragType])
        collectionView.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        collectionView.setDraggingSourceOperationMask(.copy, forLocal: false)
        collectionView.frame = NSRect(x: 0, y: 0, width: 800, height: 528)
        collectionView.autoresizingMask = [.width]
        scroll.documentView = collectionView
        dataSource = NSCollectionViewDiffableDataSource<String, UUID>(collectionView: collectionView) { [weak self] collection, path, id in
            guard let self, let record = self.items[id] else { return nil }
            let identifier = NSUserInterfaceItemIdentifier(self.state.layout == .cards ? "card" : "list")
            let cell = collection.makeItem(withIdentifier: identifier, for: path) as! LibraryCardItem
            let request = self.request()
            cell.configure(record, thumbnails: self.thumbnails, favicons: self.favicons, isCurrent: request.isCurrent)
            return cell
        }
        dataSource.supplementaryViewProvider = { [weak self] collection, kind, path in
            let header = collection.makeSupplementaryView(ofKind: kind, withIdentifier: .init("day"), for: path) as! LibraryDayHeader
            if let self, self.groups.indices.contains(path.section) {
                header.label.stringValue = self.groups[path.section].title
                header.textInset = self.state.layout == .list ? ChromeTokens.Arc.headerTextX : 0
            }
            return header
        }
        strip.onQuery = { [weak self] in self?.setQuery($0) }
        strip.onSection = { [weak self] in self?.selectSection($0) }
        strip.onLayout = { [weak self] in self?.setLayout($0) }
        strip.onFilter = { [weak self] value in
            guard let self else { return }; self.state.unreadOnly = value; self.invalidateContent(); self.scheduleRefresh()
        }
        strip.onSort = { [weak self] value in
            guard let self else { return }; self.state.sort = value; self.invalidateContent(); self.scheduleRefresh()
        }
        strip.onActivityFilter = { [weak self] in self?.activity?.model.filter = $0 }
        strip.onEscape = { [weak self] in self?.escape() }
        strip.actionItems = { [weak self] in self?.menuItems() ?? [] }
    }

    func open(_ section: LibrarySection, originSpace: SpaceKey?, scope: LibraryPanelScope) {
        _ = view
        tearDownPresentation()
        state.open(section: section, originSpace: originSpace, scope: scope)
        activateSection()
    }

    func selectSection(_ section: LibrarySection) {
        guard state.isOpen else { return }
        tearDownPresentation()
        state.select(section)
        activateSection()
    }

    private func activateSection() {
        groups = []; items = [:]; errorMessage = nil; loadedSection = false
        updateProfileName()
        profileObservation = LibrarySourceObservation(read: { [weak self] in
            _ = self?.library.spaceLibrary
        }, changed: { [weak self] in self?.updateProfileName() })
        (sources[state.section] as? DownloadsSource)?.activate()
        updateActivity()
        applySnapshot()
        collectionView.setAccessibilityIdentifier(state.section.accessibilityIdentifier)
        installLayout(); strip.update()
        view.window?.makeFirstResponder(collectionView)
        activity?.focusList()
        observation = sources[state.section]?.observe { [weak self] in
            guard let self, self.state.isOpen, !self.mutating else { return }
            self.scheduleRefresh()
        }
        scheduleRefresh()
    }

    private func updateProfileName() {
        let profiles = library.spaceLibrary.profiles()
        if profiles.count > 1, case .profile(let id) = state.scope {
            state.profileName = profiles.first { $0.id == id }?.name
        } else { state.profileName = nil }
        strip.update()
    }

    func setQuery(_ query: String) {
        guard state.query != query else { return }
        state.query = query; invalidateContent(); scheduleRefresh()
        activity?.model.query = query
    }

    private func invalidateContent() {
        state.invalidate(); state.selection = []; needsImageRefresh = true
        cancelCellImages(); thumbnails.cancelAll(); closePreview()
        strip.update()
    }

    func setLayout(_ layout: LibraryLayout) {
        state.layout = layout
        cancelCellImages(); thumbnails.cancelAll()
        installLayout()
        collectionView.reloadData()
        restoreSelection(); strip.update()
    }

    private func request() -> LibraryRequest {
        let generation = state.generation
        let windowID = state.windowID
        let origin = state.originSpace
        let scope = state.scope
        return LibraryRequest(windowID: windowID, originSpace: origin, scope: scope, generation: generation,
                              query: state.query, unreadOnly: state.unreadOnly, sort: state.sort,
                              isCurrent: { [weak self] in
            guard let self else { return false }
            return self.host != nil && self.state.isOpen && self.state.generation == generation
                && self.state.windowID == windowID && self.state.originSpace == origin && self.state.scope == scope
        })
    }

    func waitForRefresh() async {
        while let task = refreshTask {
            let id = refreshID
            await task.value
            if id == refreshID { return }
        }
    }

    private func scheduleRefresh() {
        refreshPending = true
        guard refreshTask == nil, !mutating, state.isOpen else { return }
        // Observers join the worker that a mutation awaits instead of replacing it.
        let id = UUID(); refreshID = id
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.refreshID == id, self.refreshPending, !Task.isCancelled {
                self.refreshPending = false
                await self.loadContent()
            }
            if self.refreshID == id { self.refreshTask = nil }
        }
    }

    func refresh() async {
        scheduleRefresh()
        await waitForRefresh()
    }

    private func loadContent() async {
        guard state.isOpen, !mutating, let source = sources[state.section] else { return }
        let request = request()
        let load = UUID(); loadID = load
        do {
            let result = try await source.load(request)
            try request.check()
            guard loadID == load else { return }
            groups = result; errorMessage = nil; loadedSection = true
            applySnapshot()
            strip.update()
        } catch is CancellationError {
        } catch {
            guard request.isCurrent(), loadID == load else { return }
            if (error as? BrowserLibraryController.Failure) == .staleQuery { scheduleRefresh(); return }
            errorMessage = "\(state.section.title) could not be loaded. Try Again."
            groups = []; applySnapshot()
        }
    }

    private func applySnapshot() {
        let old = items
        var groupIndices: [String: Int] = [:]
        var seenItems = Set<UUID>()
        var uniqueGroups: [LibraryGroup] = []
        for group in groups {
            let uniqueItems = group.items.filter { seenItems.insert($0.id).inserted }
            if let index = groupIndices[group.id] { uniqueGroups[index].items.append(contentsOf: uniqueItems) }
            else {
                groupIndices[group.id] = uniqueGroups.count
                uniqueGroups.append(LibraryGroup(id: group.id, title: group.title, items: uniqueItems))
            }
        }
        groups = uniqueGroups
        items = Dictionary(groups.flatMap(\.items).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        state.selection.formIntersection(items.keys)
        var snapshot = NSDiffableDataSourceSnapshot<String, UUID>()
        for group in groups {
            snapshot.appendSections([group.id]); snapshot.appendItems(group.items.map(\.id), toSection: group.id)
        }
        let changed = snapshot.itemIdentifiers.filter { old[$0] != nil && (needsImageRefresh || old[$0] != items[$0]) }
        snapshot.reloadItems(changed)
        needsImageRefresh = false
        dataSource.apply(snapshot, animatingDifferences: LibraryMotion.rows() != nil)
        restoreSelection()
        presentationCount += 1
        updateEmptyState(); strip.update()
        updateServersGrid()
        let message = errorMessage ?? (sources[state.section] as? DownloadsSource)?.folderNotice
        notice.stringValue = message ?? ""; notice.isHidden = message == nil
    }

    /// Tab Activity: its own table and bar over the card, built on show and released on hide
    /// (mac-tab-activity D1, D7). Private windows get the "not available" state instead.
    private func updateActivity() {
        guard state.section == .activity, state.scope != .privateWindow else { tearDownActivity(); return }
        guard activity == nil, let model = makeActivityModel?() else { return }
        model.query = state.query
        let container = TabActivityContainer(model: model)
        container.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(container, positioned: .below, relativeTo: notice)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: scroll.topAnchor), container.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: scroll.leadingAnchor), container.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
        ])
        activity = container
        strip.activityShown = model.filter
        container.onFilter = { [weak self] in self?.strip.activityShown = $0 }
        container.start()
    }

    private func tearDownActivity() {
        guard let activity else { return }
        activity.stop()
        activity.removeFromSuperview()
        self.activity = nil
    }

    /// ⌥S and ⌥A while Tab Activity has the keyboard (D8, mac-controls D6): never while an input
    /// method composes or the search field edits, and only when the action applies.
    func handleActivityKey(_ event: NSEvent) -> Bool {
        guard let activity, state.isOpen, canInteract(), view.window?.attachedSheet == nil,
              !SurfaceKeys.isComposing(in: view.window) else { return false }
        if let editor = view.window?.firstResponder as? NSTextView, editor.isFieldEditor { return false }
        let model = activity.model
        let action: (() -> Void)?
        if SurfaceKeys.activitySleep.matches(event) {
            action = model.sleepPlan.sleep.isEmpty ? nil : { model.sleepSelected() }
        } else if SurfaceKeys.activitySelectAll.matches(event) {
            action = model.canSelectAll ? { model.selectAll() } : nil
        } else {
            action = nil
        }
        guard let action else { return false }
        if !event.isARepeat { action() }
        return true
    }

    /// Local Servers is a tile grid, not the collection view.
    private func updateServersGrid() {
        let showing = state.section == .servers
        scroll.isHidden = state.section.drawsOwnContent
        guard showing else { serversGrid?.isHidden = true; return }
        if serversGrid == nil {
            let grid = NSHostingView(rootView: LocalServersGrid(model: serversModel))
            grid.sizingOptions = []
            grid.setAccessibilityIdentifier("serversGrid")
            grid.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(grid, positioned: .below, relativeTo: notice)
            NSLayoutConstraint.activate([
                grid.topAnchor.constraint(equalTo: scroll.topAnchor), grid.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
                grid.leadingAnchor.constraint(equalTo: scroll.leadingAnchor), grid.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            ])
            serversGrid = grid
            serversModel.onOpen = { [weak self] id, newTab in
                self?.select(ids: [id]); self?.run(newTab ? .openInNewTab : .open)
            }
            serversModel.onCopy = { [weak self] id in self?.select(ids: [id]); self?.run(.copyAddress) }
            serversIconListener = LocalServerIcons.shared.addListener { [weak self] in self?.refreshServerIcons() }
        }
        serversModel.filtered = !state.query.isEmpty
        serversModel.servers = groups.flatMap(\.items).compactMap { item in
            item.server.map { LocalServerTileItem(id: item.id, server: $0) }
        }
        refreshServerIcons()
        serversGrid?.isHidden = items.isEmpty
    }

    private func refreshServerIcons() {
        var icons: [UUID: NSImage] = [:]
        for tile in serversModel.servers {
            if let image = LocalServerIcons.shared.image(for: tile.server) { icons[tile.id] = image }
        }
        if icons.keys != serversModel.icons.keys || icons.contains(where: { serversModel.icons[$0.key] !== $0.value }) {
            serversModel.icons = icons
        }
    }

    private func updateEmptyState() {
        empty?.removeFromSuperview(); empty = nil
        guard items.isEmpty else { return }
        let privateScope = state.scope == .privateWindow && !state.section.isStoreless
        if state.section == .activity, !privateScope { return }
        let title: String
        let message: String
        if privateScope { title = "Not available in private windows"; message = "" }
        else if state.section == .servers, !loadedSection, errorMessage == nil { title = "Looking for Servers…"; message = "" }
        else if let errorMessage { title = "\(state.section.title) Unavailable"; message = errorMessage }
        else if !state.query.isEmpty { title = "No Results"; message = "Try a different search." }
        else {
            switch state.section {
            case .downloads: title = "No Downloads"; message = "Files you download appear here."
            case .history: title = "No History"; message = "Pages you visit appear here."
            case .bookmarks: title = "No Bookmarks"; message = "Add bookmarks with ⌘D."
            case .servers: title = "No Local Servers"; message = "Web servers running on this Mac, like localhost:3000, appear here."
            case .activity: title = "No Tabs"; message = ""
            case .readingList:
                title = state.unreadOnly ? "No Unread Items" : "Nothing to Read"
                message = state.unreadOnly ? "Everything in the list is read." : "Add pages with ⌘⇧D."
            }
        }
        let hosted = NSHostingView(rootView: LibraryEmptyState(title: title, symbol: state.section.symbol, message: message))
        hosted.translatesAutoresizingMaskIntoConstraints = false
        // Its own size places it; it asks nothing of the window.
        hosted.sizingOptions = [.intrinsicContentSize]
        view.addSubview(hosted)
        NSLayoutConstraint.activate([
            hosted.centerXAnchor.constraint(equalTo: scroll.centerXAnchor), hosted.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            hosted.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor), hosted.heightAnchor.constraint(lessThanOrEqualTo: scroll.heightAnchor)
        ])
        empty = hosted
    }

    private func installLayout() {
        let cards = state.layout == .cards
        let history = state.section == .history
        collectionView.collectionViewLayout = NSCollectionViewCompositionalLayout { _, environment in
            let card = ChromeTokens.Arc.libraryCard
            let gap = ChromeTokens.Arc.libraryCardGap
            let margin = ChromeTokens.Arc.libraryMargin
            let height = cards ? card.height : ChromeTokens.Arc.rowHeight
            let itemSize = NSCollectionLayoutSize(widthDimension: cards ? .absolute(card.width) : .fractionalWidth(1), heightDimension: .absolute(height))
            let item = NSCollectionLayoutItem(layoutSize: itemSize)
            let width = environment.container.effectiveContentSize.width
            let columns = cards ? max(1, Int((width - 2 * margin + gap) / (card.width + gap))) : 1
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(height)), subitems: Array(repeating: item, count: columns))
            group.interItemSpacing = .fixed(gap)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = cards ? gap : ChromeTokens.Arc.rowGap
            // A History list row follows its day header closely; the full margin there read as a
            // 44 pt gap against the 41 pt row pitch.
            let top = history && !cards ? 4 : margin
            section.contentInsets = NSDirectionalEdgeInsets(top: top, leading: cards ? margin : 0, bottom: margin, trailing: cards ? margin : 0)
            if history {
                section.boundarySupplementaryItems = [NSCollectionLayoutBoundarySupplementaryItem(layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(ChromeTokens.Arc.headerRow)), elementKind: NSCollectionView.elementKindSectionHeader, alignment: .top)]
            }
            return section
        }
    }

    private func restoreSelection() {
        collectionView.selectionIndexPaths = Set(state.selection.compactMap { dataSource.indexPath(for: $0) })
    }

    func selectAllItems() { select(ids: Set(items.keys)) }

    func select(ids: Set<UUID>) {
        state.selection = ids.intersection(items.keys); restoreSelection(); strip.update()
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    private func selectionChanged() {
        state.selection = Set(collectionView.selectionIndexPaths.compactMap { dataSource.itemIdentifier(for: $0) })
        strip.update()
    }
    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? LibraryCardItem)?.cancelImages()
    }

    var selectedItems: [LibraryItem] { groups.flatMap(\.items).filter { state.selection.contains($0.id) } }

    func allows(_ action: LibraryAction) -> Bool { allows(action, fromSheet: false) }

    private func allows(_ action: LibraryAction, fromSheet: Bool) -> Bool {
        guard state.isOpen, host != nil, canInteract(), !mutating,
              fromSheet || view.window?.attachedSheet == nil else { return false }
        if !state.section.isStoreless && (state.scope == .privateWindow || !library.isAvailable) { return false }
        switch action {
        case .add: return state.section == .bookmarks
        case .clearHistory: return state.section == .history
        case .rename: return state.section == .bookmarks && selectedItems.count == 1
        case .moveUp, .moveDown:
            return selectedItems.count == 1 && allows(.reorder([]), fromSheet: fromSheet)
        case .reorder:
            return state.section == .bookmarks && state.query.isEmpty && state.sort == .original && !selectedItems.isEmpty
        case .remove: return state.section != .history && state.section != .servers && !selectedItems.isEmpty
        case .markRead: return state.section == .readingList && !selectedItems.isEmpty
        case .cancel: return state.section == .downloads && selectedItems.contains { $0.isDownloading }
        case .retry: return state.section == .downloads && selectedItems.contains { $0.downloadPhase != .inProgress && $0.downloadPhase != .completed }
        case .preview, .reveal:
            return state.section == .downloads && !selectedItems.isEmpty && selectedItems.allSatisfy(fileAvailable)
        case .open, .openInNewTab:
            return !selectedItems.isEmpty && (state.section != .downloads || selectedItems.allSatisfy(fileAvailable))
        case .copyAddress: return state.section != .downloads && !selectedItems.isEmpty
        }
    }

    private func fileAvailable(_ item: LibraryItem) -> Bool {
        item.file != nil && !item.fileMissing
    }

    @discardableResult
    func perform(_ action: LibraryAction) async -> LibraryEffect {
        guard allows(action), let source = sources[state.section] else { return .none }
        if action == .preview { showPreview(); return .none }
        return await perform(action, items: selectedItems, source: source, request: request())
    }

    private func perform(_ action: LibraryAction, items: [LibraryItem], source: any LibrarySectionSource, request: LibraryRequest) async -> LibraryEffect {
        guard request.isCurrent(), canInteract(), !mutating else { return .none }
        let token = UUID(); mutation = token
        cancelRefresh()
        defer { if mutation == token { mutation = nil }; strip.update() }
        do {
            let effect = try await source.perform(action, items: items, request: request)
            try request.check()
            switch effect {
            case .open(let urls):
                guard canInteract() else { return .none }
                try request.check()
                host?.open(urls)
                if !urls.isEmpty { close() }
            case .copy(let text): copyAddress(text)
            case .none:
                if state.section == .downloads && (action == .open || action == .openInNewTab) { close() }
            }
            if request.isCurrent() {
                if mutation == token { mutation = nil }
                await refresh(); try request.check()
            }
            return effect
        } catch is CancellationError { return .none }
        catch {
            guard request.isCurrent() else { return .none }
            errorMessage = "\(state.section.title) could not be updated. Try Again."
            notice.stringValue = errorMessage!; notice.isHidden = false
            return .none
        }
    }

    func run(_ action: LibraryAction) { run(action, fromSheet: false) }

    private func run(_ action: LibraryAction, fromSheet: Bool) {
        guard allows(action, fromSheet: fromSheet), let source = sources[state.section] else { return }
        if action == .preview { showPreview(); return }
        let request = request(); let items = selectedItems
        Task { @MainActor [weak self] in
            guard let self, request.isCurrent() else { return }
            _ = await self.perform(action, items: items, source: source, request: request)
        }
    }

    func menuItems() -> [NSMenuItem] {
        // Tab Activity acts through its own table and bar, not the collection's selection.
        if state.section == .activity { return [] }
        var result: [NSMenuItem] = []
        func add(_ title: String, _ action: LibraryAction) {
            result.append(LibraryMenuCommand.item(title, enabled: allows(action)) { [weak self] in self?.run(action) })
        }
        add("Open", .open)
        if state.section != .downloads { add("Open in New Tab", .openInNewTab); add("Copy Address", .copyAddress) }
        switch state.section {
        case .history:
            result.append(LibraryMenuCommand.item("Clear History…", enabled: allows(.clearHistory(.today))) { [weak self] in self?.confirmClearHistory() })
        case .bookmarks:
            result.append(LibraryMenuCommand.item("Add Bookmark…", enabled: allows(.add(URL(string: "https://example.invalid")!, ""))) { [weak self] in self?.editBookmark(rename: false) })
            result.append(LibraryMenuCommand.item("Rename…", enabled: allows(.rename(""))) { [weak self] in self?.editBookmark(rename: true) })
            add("Move Up", .moveUp); add("Move Down", .moveDown)
        case .readingList: add("Mark Read", .markRead(true)); add("Mark Unread", .markRead(false))
        case .downloads: add("Quick Look", .preview); add("Show in Finder", .reveal); add("Cancel", .cancel); add("Retry", .retry)
        case .servers, .activity: break
        }
        if state.section != .history && !state.section.drawsOwnContent {
            result.append(LibraryMenuCommand.item("Remove", enabled: allows(.remove)) { [weak self] in self?.confirmRemove() })
        }
        if errorMessage != nil {
            result.append(LibraryMenuCommand.item("Try Again") { [weak self] in self?.scheduleRefresh() })
        }
        return result
    }

    func confirmClearHistory() {
        guard allows(.clearHistory(.today)), let window = view.window else { return }
        let request = request()
        let alert = NSAlert()
        alert.messageText = "Clear browsing history?"
        alert.informativeText = "The period you choose is removed from this profile. Bookmarks, open tabs, and website data are kept."
        alert.alertStyle = .warning
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 276, height: 28))
        for range in BrowserLibraryStore.HistoryClearRange.allCases { popup.addItem(withTitle: range.title); popup.lastItem?.tag = range.rawValue }
        popup.selectItem(withTag: BrowserLibraryStore.HistoryClearRange.today.rawValue)
        popup.identifier = .init("historyClearRange")
        popup.setAccessibilityIdentifier("historyClearRange"); popup.setAccessibilityLabel("Clear")
        alert.accessoryView = popup
        alert.addButton(withTitle: "Clear History"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, request.isCurrent(), response == .alertFirstButtonReturn,
                  let range = BrowserLibraryStore.HistoryClearRange(rawValue: popup.selectedTag()) else { return }
            self.run(.clearHistory(range), fromSheet: true)
        }
    }

    func confirmRemove() {
        guard allows(.remove) else { return }
        if state.section == .downloads { run(.remove); return }
        guard let window = view.window else { return }
        let request = request(); let ids = state.selection
        let alert = NSAlert()
        let suffix = state.section == .readingList ? " from the Reading List" : ""
        alert.messageText = selectedItems.count == 1 ? "Remove “\(selectedItems[0].title)”\(suffix)?" : "Remove \(selectedItems.count) items\(suffix)?"
        alert.informativeText = state.section == .bookmarks ? "This bookmark will be removed." : "This page will be removed from the Reading List."
        alert.addButton(withTitle: "Remove"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, request.isCurrent(), response == .alertFirstButtonReturn else { return }
            self.select(ids: ids); self.run(.remove, fromSheet: true)
        }
    }

    /// Presents the same Add sheet used by the Library menu, prefilled for ⌘D.
    func presentAddBookmark(url: URL, title: String) {
        editBookmark(rename: false, url: url, title: title)
    }

    private func editBookmark(rename: Bool, url: URL? = nil, title: String = "") {
        let action: LibraryAction = rename ? .rename("") : .add(URL(string: "https://example.invalid")!, "")
        guard allows(action), let window = view.window else { return }
        let request = request(); let ids = state.selection
        let alert = NSAlert(); alert.messageText = rename ? "Rename Bookmark" : "Add Bookmark"
        let name = NSTextField(string: rename ? selectedItems[0].title : title)
        name.identifier = .init("bookmarkTitle")
        name.placeholderString = "Title"; name.setAccessibilityLabel("Title"); name.setAccessibilityIdentifier("bookmarkTitle")
        let address = NSTextField(string: url?.absoluteString ?? ""); address.placeholderString = "Address"
        address.identifier = .init("bookmarkAddress")
        address.setAccessibilityLabel("Address"); address.setAccessibilityIdentifier("bookmarkAddress")
        let fields = NSStackView(views: rename ? [name] : [name, address])
        fields.orientation = .vertical; fields.spacing = 8; fields.frame = NSRect(x: 0, y: 0, width: 320, height: rename ? 28 : 64)
        name.widthAnchor.constraint(equalToConstant: 320).isActive = true
        if !rename { address.widthAnchor.constraint(equalToConstant: 320).isActive = true }
        alert.accessoryView = fields
        alert.addButton(withTitle: rename ? "Rename" : "Add"); alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, request.isCurrent(), response == .alertFirstButtonReturn else { return }
            self.select(ids: ids)
            if rename { self.run(.rename(name.stringValue), fromSheet: true) }
            else if let url = URL(string: address.stringValue), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
                self.run(.add(url, name.stringValue), fromSheet: true)
            } else { self.errorMessage = "Enter a valid web address."; self.notice.stringValue = self.errorMessage!; self.notice.isHidden = false }
        }
    }

    func escape() {
        if let sheet = view.window?.attachedSheet { view.window?.endSheet(sheet, returnCode: .cancel); return }
        if !previewAccess.isEmpty { closePreview(); return }
        if let editor = view.window?.firstResponder as? NSTextView, editor.hasMarkedText() { editor.unmarkText(); return }
        if strip.dismissSearchPopover() { return }
        if activity?.model.clearSelection() == true { return }
        if !state.query.isEmpty { setQuery(""); return }
        close()
    }
    override func cancelOperation(_ sender: Any?) { escape() }

    func close() {
        guard state.isOpen else { return }
        state.close(); tearDownPresentation(); clearContent(); host?.close()
    }

    /// Integration calls this when the covering view is removed or its owner closes.
    func invalidate() {
        state.close(); tearDownPresentation(); clearContent()
        if let serversIconListener { LocalServerIcons.shared.removeListener(serversIconListener) }
        serversIconListener = nil
        serversModel.servers = []; serversModel.icons = [:]
    }

    private func clearContent() {
        groups = []; items = [:]
        if isViewLoaded {
            dataSource.apply(NSDiffableDataSourceSnapshot<String, UUID>(), animatingDifferences: false)
            empty?.removeFromSuperview(); empty = nil
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        if state.isOpen { view.window?.makeFirstResponder(collectionView) }
    }

    private func tearDownPresentation() {
        tearDownActivity()
        cancelRefresh(); mutation = nil
        observation?.cancel(); observation = nil
        profileObservation?.cancel(); profileObservation = nil
        cancelCellImages(); thumbnails.cancelAll(clearCache: true); closePreview()
        if ownsFavicons { favicons.reset() }
        _ = strip.dismissSearchPopover()
        if let sheet = viewIfLoaded?.window?.attachedSheet { viewIfLoaded?.window?.endSheet(sheet, returnCode: .cancel) }
        dragIDs = []; dragRequest = nil
    }

    private func cancelRefresh() {
        refreshTask?.cancel(); refreshTask = nil
        refreshID = UUID(); loadID = UUID(); refreshPending = false
    }
    private func cancelCellImages() {
        for cell in collectionView.visibleItems() { (cell as? LibraryCardItem)?.cancelImages() }
    }

    func showPreview() {
        guard allows(.preview) else { return }
        closePreview()
        previewAccess = selectedItems.compactMap { $0.file.flatMap(LibraryFileAccess.init) }
        guard !previewAccess.isEmpty else { return }
        if let presentPreview { presentPreview(self); return }
        guard let panel = QLPreviewPanel.shared() else { closePreview(); return }
        panel.updateController()
        guard panel.currentController as? LibraryViewController === self else { closePreview(); return }
        panel.dataSource = self; panel.delegate = self
        panel.reloadData(); panel.makeKeyAndOrderFront(nil)
    }
    private func closePreview() {
        releasePreviewAccess()
        if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(),
           panel.currentController as? LibraryViewController === self {
            panel.dataSource = nil; panel.delegate = nil; panel.orderOut(nil)
        }
    }
    private func releasePreviewAccess() {
        for access in previewAccess { access.close() }; previewAccess = []
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object is QLPreviewPanel { closePreview() }
    }
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { state.isOpen && state.section == .downloads && !previewAccess.isEmpty }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil; panel.delegate = nil
        releasePreviewAccess()
    }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewAccess.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard previewAccess.indices.contains(index) else { return nil }; return previewAccess[index].url as NSURL
    }
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        if event.type == .keyDown && (event.keyCode == 53 || event.keyCode == 49) { closePreview(); return true }; return false
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> (any NSPasteboardWriting)? {
        guard state.section == .bookmarks, allows(.copyAddress),
              let id = dataSource.itemIdentifier(for: indexPath), let record = items[id] else { return nil }
        let item = NSPasteboardItem()
        if allows(.reorder([])) { item.setString(id.uuidString, forType: Self.dragType) }
        item.setString(record.url.absoluteString, forType: .URL)
        item.setString(record.url.absoluteString, forType: .string)
        return item
    }
    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forItemsAt indexPaths: Set<IndexPath>) {
        let ids = Set(indexPaths.compactMap { dataSource.itemIdentifier(for: $0) })
        dragIDs = groups.flatMap(\.items).map(\.id).filter { ids.contains($0) }; dragRequest = request()
    }
    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: any NSDraggingInfo, proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>, dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard draggingInfo.draggingSource as? NSCollectionView === collectionView,
              dragRequest?.isCurrent() == true, allows(.reorder([])) else { return [] }
        proposedDropOperation.pointee = .before; return .move
    }
    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: any NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        guard draggingInfo.draggingSource as? NSCollectionView === collectionView,
              dragRequest?.isCurrent() == true, allows(.reorder([])), !dragIDs.isEmpty else { return false }
        let original = groups.flatMap(\.items).map(\.id)
        let target = min(indexPath.item, original.count)
        let insertion = original.prefix(target).filter { !dragIDs.contains($0) }.count
        var order = original.filter { !dragIDs.contains($0) }
        order.insert(contentsOf: dragIDs, at: insertion)
        run(.reorder(order)); dragIDs = []; dragRequest = nil; return true
    }
}

@MainActor
final class LibraryCollectionView: NSCollectionView {
    weak var owner: LibraryViewController?
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        if event.charactersIgnoringModifiers == "f" { owner?.strip.focusSearch(); return true }
        if event.charactersIgnoringModifiers == "a" { owner?.selectAllItems(); return true }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        let command = event.modifierFlags.contains(.command)
        if command && event.charactersIgnoringModifiers == "f" { owner?.strip.focusSearch(); return }
        if command && event.charactersIgnoringModifiers == "a" { owner?.selectAllItems(); return }
        switch event.keyCode {
        case 36, 76: owner?.run(.openInNewTab)
        case 49: owner?.showPreview()
        case 51, 117: owner?.confirmRemove()
        case 53: owner?.escape()
        default: super.keyDown(with: event)
        }
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            if !selectionIndexPaths.contains(path) {
                selectionIndexPaths = [path]
                owner?.collectionView(self, didSelectItemsAt: [path])
            }
            owner?.run(.openInNewTab)
            return
        }
        super.mouseDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        if let path = indexPathForItem(at: point), !selectionIndexPaths.contains(path) {
            selectionIndexPaths = [path]
            delegate?.collectionView?(self, didSelectItemsAt: [path])
        }
        let menu = NSMenu(); menu.autoenablesItems = false
        for item in owner?.menuItems() ?? [] { menu.addItem(item) }; return menu
    }
}

@MainActor
private final class LibraryRootView: NSView {
    weak var owner: LibraryViewController?
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ChromeTokens.Arc.pageGround(dark: dark).setFill(); bounds.fill()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if owner?.state.isOpen == true, event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "f" {
            owner?.strip.focusSearch(); return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
