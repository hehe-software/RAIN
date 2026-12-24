// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

@MainActor
final class LibraryMenuCommand: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func invoke(_ sender: Any?) { run() }

    static func item(_ title: String, enabled: Bool = true, run: @escaping () -> Void) -> NSMenuItem {
        let command = LibraryMenuCommand(run)
        let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
        item.target = command; item.representedObject = command; item.isEnabled = enabled
        return item
    }
}

@MainActor
final class LibraryStrip: NSView, NSSearchFieldDelegate {
    let searchField = NSSearchField()
    private let title = NSTextField(labelWithString: "")
    private let sections = NSPopUpButton()
    private let layouts = NSSegmentedControl(labels: ["Cards", "List"], trackingMode: .selectOne, target: nil, action: nil)
    private let filter = NSSegmentedControl(labels: ["All", "Unread"], trackingMode: .selectOne, target: nil, action: nil)
    private let sort = NSPopUpButton()
    /// Tab Activity's Awake, Asleep, All: in the header beside the search, where a window's
    /// scope control sits, not a second row of controls in the page (`mac-sidebar-details`).
    private let activityFilter = NSSegmentedControl(labels: TabActivityModel.Filter.allCases.map(\.rawValue),
                                                    trackingMode: .selectOne, target: nil, action: nil)
    /// Rain's icon button (`mac-controls`): a pull-down pop-up drew "•••" with a chevron beside it.
    private let more = ChromeButton()
    /// Rain's icon button (`mac-controls` D6i), shown when the strip has no room for its field.
    private let searchButton = ChromeButton()
    private let popover = NSPopover()
    private let popoverField = NSSearchField()
    private let state: LibraryState
    /// The header shares the page's margin, so the title stands over the content's leading edge
    /// and the controls end on its trailing one (`mac-sidebar-details`; it was 12 and 8).
    private let leadingInset: CGFloat = ChromeTokens.Arc.libraryMargin
    var sidebarHidden = false { didSet { update() } }
    var onQuery: (String) -> Void = { _ in }
    var onSection: (LibrarySection) -> Void = { _ in }
    var onLayout: (LibraryLayout) -> Void = { _ in }
    var onFilter: (Bool) -> Void = { _ in }
    var onActivityFilter: (TabActivityModel.Filter) -> Void = { _ in }
    /// What Tab Activity shows now; the page sets it when the section opens.
    var activityShown = TabActivityModel.Filter.awake { didSet { if activityShown != oldValue { update() } } }
    /// A private window has no Tab Activity, so nothing to filter.
    private var showsActivityFilter: Bool { state.section == .activity && state.scope != .privateWindow }
    var onSort: (LibrarySort) -> Void = { _ in }
    var onEscape: () -> Void = {}
    var actionItems: () -> [NSMenuItem] = { [] }

    init(state: LibraryState) {
        self.state = state
        super.init(frame: .zero)
        for child in [title, sections, searchField, layouts, filter, activityFilter, sort, more, searchButton] { addSubview(child) }
        title.font = .systemFont(ofSize: ChromeTokens.Arc.headerFontSize, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        for field in [searchField, popoverField] {
            field.delegate = self; field.sendsSearchStringImmediately = true
            field.controlSize = .regular
        }
        for section in LibrarySection.allCases { sections.addItem(withTitle: section.title) }
        for value in LibrarySort.allCases { sort.addItem(withTitle: value.rawValue) }
        sections.target = self; sections.action = #selector(sectionChanged)
        layouts.target = self; layouts.action = #selector(layoutChanged)
        filter.target = self; filter.action = #selector(filterChanged)
        activityFilter.target = self; activityFilter.action = #selector(activityFilterChanged)
        activityFilter.setAccessibilityIdentifier("tabActivity.filter")
        activityFilter.setAccessibilityLabel("Show")
        sort.target = self; sort.action = #selector(sortChanged)
        searchButton.target = self; searchButton.action = #selector(focusSearch)
        searchButton.image = ChromeButton.symbol("magnifyingglass", label: "Search Library", pointSize: 13)
        searchButton.setAccessibilityLabel("Search Library")
        searchButton.contentTintColor = .secondaryLabelColor
        // ⌘F opens the same search wherever the Library has the keyboard (`LibraryViewController`).
        searchButton.toolTip = "Search Library (⌘F)"
        sections.font = .systemFont(ofSize: ChromeTokens.Arc.headerFontSize, weight: .semibold)
        // The section pop-up keeps the title's small frame; the others are regular controls.
        sections.controlSize = .small
        for control in [layouts, filter, activityFilter, sort] as [NSControl] { control.controlSize = .regular }
        more.setAccessibilityRole(.menuButton)
        more.target = self; more.action = #selector(showMore)
        more.image = ChromeButton.symbol("ellipsis.circle", label: "Library actions", pointSize: 15)
        more.contentTintColor = .secondaryLabelColor
        more.toolTip = "More"
        layouts.setAccessibilityLabel("Library view")
        sort.setAccessibilityLabel("Sort")
        filter.setAccessibilityIdentifier("readingListUnreadOnly")
        sections.setAccessibilityLabel("Library section")
        more.setAccessibilityLabel("Library actions")
        let controller = NSViewController()
        controller.view = NSView(frame: NSRect(x: 0, y: 0, width: 264, height: 44))
        popoverField.frame = NSRect(x: 12, y: 10, width: 240, height: 24)
        controller.view.addSubview(popoverField)
        popover.contentViewController = controller
        popover.behavior = .transient
        update()
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }
    override var isFlipped: Bool { true }

    func update() {
        let suffix = state.profileName.map { " · \($0)" } ?? ""
        title.stringValue = state.section.title + suffix
        sections.selectItem(at: LibrarySection.allCases.firstIndex(of: state.section) ?? 0)
        sections.selectedItem?.title = state.section.title + suffix
        for (index, section) in LibrarySection.allCases.enumerated() where section != state.section {
            sections.item(at: index)?.title = section.title
        }
        for field in [searchField, popoverField] {
            if field.stringValue != state.query { field.stringValue = state.query }
            field.placeholderString = "Search \(state.section.title)"
            field.setAccessibilityIdentifier(state.section.rawValue + "Search")
        }
        layouts.selectedSegment = state.layout == .cards ? 0 : 1
        filter.selectedSegment = state.unreadOnly ? 1 : 0
        activityFilter.selectedSegment = TabActivityModel.Filter.allCases.firstIndex(of: activityShown) ?? 0
        sort.selectItem(at: LibrarySort.allCases.firstIndex(of: state.sort) ?? 0)
        needsLayout = true
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for (label, layout) in state.section.hasLayouts ? [("Cards", LibraryLayout.cards), ("List", .list)] : [] {
            let item = LibraryMenuCommand.item(label) { [weak self] in self?.onLayout(layout) }
            item.state = state.layout == layout ? .on : .off; menu.addItem(item)
        }
        if state.section.supportsSort {
            menu.addItem(.separator())
            for sort in LibrarySort.allCases {
                let item = LibraryMenuCommand.item(sort.rawValue) { [weak self] in self?.onSort(sort) }
                item.state = state.sort == sort ? .on : .off; menu.addItem(item)
            }
        }
        if state.section == .readingList {
            menu.addItem(.separator())
            for (name, unread) in [("All", false), ("Unread", true)] {
                let item = LibraryMenuCommand.item(name) { [weak self] in self?.onFilter(unread) }
                item.state = state.unreadOnly == unread ? .on : .off; menu.addItem(item)
            }
        }
        if showsActivityFilter {
            for value in TabActivityModel.Filter.allCases {
                let item = LibraryMenuCommand.item(value.rawValue) { [weak self] in
                    self?.activityShown = value; self?.onActivityFilter(value)
                }
                item.state = activityShown == value ? .on : .off; menu.addItem(item)
            }
        }
        let actions = actionItems()
        if !actions.isEmpty, menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
        for item in actions { menu.addItem(item) }
        while menu.items.first?.isSeparatorItem == true { menu.removeItem(at: 0) }
    }

    @objc private func showMore() {
        let menu = NSMenu(); menu.autoenablesItems = false
        menuNeedsUpdate(menu)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.isFlipped ? more.bounds.height + 4 : -4), in: more)
    }

    override func layout() {
        super.layout()
        let gap: CGFloat = 8
        let leading = leadingInset
        let trailing = leadingInset - (ChromeTokens.Arc.stripHit - 16) / 2
        let titleWidth = ceil(sidebarHidden ? sections.fittingSize.width : title.fittingSize.width)
        let moreWidth = ChromeTokens.Arc.stripHit
        // Local Servers is one tile grid: no Cards/List choice.
        let layoutsWidth = state.section.hasLayouts ? ceil(layouts.fittingSize.width) : 0
        let sortWidth = ceil(sort.fittingSize.width)
        let filterWidth = ceil(filter.fittingSize.width)
        var controlsWidth = moreWidth + gap + (state.section.hasLayouts ? layoutsWidth + gap : 0)
        if state.section.supportsSort { controlsWidth += sortWidth + gap }
        if state.section == .readingList { controlsWidth += filterWidth + gap }
        let activityWidth = ceil(activityFilter.fittingSize.width)
        if showsActivityFilter { controlsWidth += activityWidth + gap }
        let fixedWidth = leading + titleWidth + gap + controlsWidth + trailing
        let narrow = bounds.width < fixedWidth + 200
        title.isHidden = sidebarHidden; sections.isHidden = !sidebarHidden
        searchField.isHidden = narrow; searchButton.isHidden = !narrow
        layouts.isHidden = narrow || !state.section.hasLayouts; sort.isHidden = narrow || !state.section.supportsSort
        filter.isHidden = narrow || state.section != .readingList
        activityFilter.isHidden = narrow || !showsActivityFilter
        var right = bounds.width - trailing
        func place(_ view: NSView, width: CGFloat) {
            right -= width
            let height = view is ChromeButton ? ChromeTokens.Arc.stripHit : max(ChromeTokens.Control.small, ceil(view.fittingSize.height))
            view.frame = NSRect(x: right, y: (ChromeTokens.Arc.strip - height) / 2, width: width, height: height)
            right -= gap
        }
        place(more, width: moreWidth)
        if narrow { place(searchButton, width: ChromeTokens.Arc.stripHit) }
        else {
            if !sort.isHidden { place(sort, width: sortWidth) }
            if !filter.isHidden { place(filter, width: filterWidth) }
            if !activityFilter.isHidden { place(activityFilter, width: activityWidth) }
            if !layouts.isHidden { place(layouts, width: layoutsWidth) }
            place(searchField, width: min(280, max(200, bounds.width - fixedWidth)))
        }
        let titleFrame = NSRect(x: leading, y: (ChromeTokens.Arc.strip - 22) / 2, width: max(0, right - leading), height: 22)
        title.frame = titleFrame; sections.frame = titleFrame
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ChromeTokens.Arc.pageGround(dark: dark).setFill(); bounds.fill()
        NSColor.separatorColor.setFill(); NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
    }

    @objc func focusSearch() {
        if searchField.isHidden {
            popover.show(relativeTo: searchButton.bounds, of: searchButton, preferredEdge: .maxY)
            popoverField.window?.makeFirstResponder(popoverField)
        } else { window?.makeFirstResponder(searchField) }
    }
    func dismissSearchPopover() -> Bool {
        guard popover.isShown else { return false }
        popover.close(); return true
    }
    @objc private func sectionChanged() { onSection(LibrarySection.allCases[sections.indexOfSelectedItem]) }
    @objc private func layoutChanged() { onLayout(layouts.selectedSegment == 0 ? .cards : .list) }
    @objc private func filterChanged() { onFilter(filter.selectedSegment == 1) }
    @objc private func activityFilterChanged() {
        let value = TabActivityModel.Filter.allCases[max(0, activityFilter.selectedSegment)]
        activityShown = value; onActivityFilter(value)
    }
    @objc private func sortChanged() { onSort(LibrarySort.allCases[sort.indexOfSelectedItem]) }
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField else { return }
        onQuery(field.stringValue)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard commandSelector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if textView.hasMarkedText() { textView.unmarkText() }
        else { onEscape() }
        return true
    }
}
