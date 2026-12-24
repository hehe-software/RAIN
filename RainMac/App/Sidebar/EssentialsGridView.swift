// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// Up to four columns fill the available grid width.
enum EssentialsMetrics {
    static let rowHeight = ChromeTokens.Arc.tileHeight
    static let spacing = ChromeTokens.Arc.tileGap

    static func columns(width: CGFloat, collapsed: Bool, itemCount: Int = ChromeTokens.Arc.tileMaxColumns) -> Int {
        max(1, min(ChromeTokens.Arc.tileMaxColumns, itemCount))
    }

    static func itemSize(width: CGFloat, collapsed: Bool, itemCount: Int = ChromeTokens.Arc.tileMaxColumns) -> NSSize {
        let count = columns(width: width, collapsed: false, itemCount: itemCount)
        let available = Motion.finite(width) ? width : 0
        return NSSize(width: max(1, (available - CGFloat(count - 1) * spacing) / CGFloat(count)), height: rowHeight)
    }

    static func height(itemCount: Int, width: CGFloat, collapsed: Bool) -> CGFloat {
        guard itemCount > 0, width > 1 else { return 0 }
        let columns = columns(width: width, collapsed: false, itemCount: itemCount)
        let rows = Int(ceil(Double(itemCount) / Double(columns)))
        return CGFloat(rows) * rowHeight + CGFloat(max(0, rows - 1)) * spacing
    }
}

/// Sizes tiles from the collection view's current width at prepare time.
/// Computing the size earlier, while a collapse animation still holds the old
/// width, left the expanded grid on that stale size after the sidebar grew back.
final class EssentialsFlowLayout: NSCollectionViewFlowLayout {
    var itemCount = 0 {
        didSet {
            guard itemCount != oldValue else { return }
            invalidateLayout()
        }
    }

    private(set) var preparedWidth: CGFloat = -1
    private var preparing = false

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != preparedWidth
    }

    override func prepare() {
        guard !preparing else { return }
        preparing = true
        defer { preparing = false }
        installMetrics(width: collectionView?.bounds.width ?? 0)
        super.prepare()
    }

    /// Installs the item size for `width`. Returns whether the layout attributes changed.
    @discardableResult
    func installMetrics(width: CGFloat) -> Bool {
        guard Motion.finite(width), width > 1 else { return false }
        var size = EssentialsMetrics.itemSize(width: width, collapsed: false, itemCount: itemCount)
        // Flooring alone leaves no slack at integral widths (232 with three tiles).
        // Reserve a point across the row; placeTiles restores the exact fill width.
        let columns = EssentialsMetrics.columns(width: width, collapsed: false, itemCount: itemCount)
        size.width = max(1, floor(size.width - 1 / CGFloat(columns)))
        let insets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        let changed = itemSize != size || sectionInset.left != insets.left || preparedWidth != width
        itemSize = size
        sectionInset = insets
        preparedWidth = width
        return changed
    }
}

/// The current profile's essentials. The data source is retained here because
/// `NSCollectionView.dataSource` is weak.
@MainActor
final class EssentialsGridView: NSCollectionView {
    var onHeightChange: (() -> Void)?
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)?
    var onDragState: ((Bool) -> Void)?
    var faviconForItem: ((UUID) -> NSImage?)?
    /// Last reported load progress per essential id, for cell (re)configuration.
    var loadingProgressForItem: ((UUID) -> Double)?
    var contextMenu: ((SidebarModel.Item) -> NSMenu?)?

    var hasDisplayedItems: Bool { !source.items.isEmpty }

    func displayedItemID(at path: IndexPath) -> UUID? {
        guard path.section == 0, source.items.indices.contains(path.item) else { return nil }
        return source.items[path.item].id
    }

    func displayedItemID(at point: NSPoint) -> UUID? {
        for index in source.items.indices {
            guard let tile = item(at: IndexPath(item: index, section: 0))?.view else { continue }
            var frame = tile.frame
            if let layer = tile.layer {
                frame.origin.x += Motion.current(layer, "transform.translation.x")
                frame.origin.y += Motion.current(layer, "transform.translation.y")
            }
            if frame.contains(point) { return source.items[index].id }
        }
        return nil
    }

    private let source = EssentialSource()
    private let flow = EssentialsFlowLayout()
    private var items: [SidebarModel.Item] = []
    private var accent: NSColor = .controlAccentColor
    private var inLayout = false
    private var laidOutColumns: Int?
    private var tileGhosts: [UUID: Int] = [:]
    private var tileGeneration = MotionGeneration()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        flow.minimumInteritemSpacing = EssentialsMetrics.spacing
        flow.minimumLineSpacing = EssentialsMetrics.spacing
        flow.itemSize = NSSize(width: 50, height: EssentialsMetrics.rowHeight)
        collectionViewLayout = flow
        source.owner = self
        dataSource = source
        backgroundColors = [.clear]
        isSelectable = false
        register(EssentialCell.self, forItemWithIdentifier: EssentialCell.reuseID)
        setAccessibilityIdentifier("essentialsGrid")
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Pinned")
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    // Offscreen review windows can report an empty visibleRect. Keep that fallback
    // clipped to the viewport so the collection still virtualizes scrolling tiles.
    override var visibleRect: NSRect {
        let rect = super.visibleRect
        if rect.width > 1, rect.height > 1 { return rect }
        guard let clip = enclosingScrollView?.contentView else { return bounds }
        return convert(clip.bounds, from: clip).intersection(bounds)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("EssentialsGridView is created in code")
    }

    override func setFrameSize(_ newSize: NSSize) {
        let height = EssentialsMetrics.height(itemCount: source.items.count, width: newSize.width, collapsed: false)
        let size = NSSize(width: newSize.width, height: max(newSize.height, height))
        let changed = frame.size != size
        super.setFrameSize(size)
        if changed { noteWidth(size.width); needsLayout = true }
    }

    func setItems(_ items: [SidebarModel.Item], collapsed: Bool, accent: NSColor) {
        self.accent = accent
        flow.itemCount = items.count
        // Motion policy changes presentation, never collection identity. In particular,
        // hosted/offscreen updates must not reload unchanged tiles and lose focus.
        if tileGhosts.isEmpty, self.items.map(\.id) == items.map(\.id), numberOfItems(inSection: 0) == items.count {
            self.items = items
            source.items = items
            for (index, item) in items.enumerated() {
                let path = IndexPath(item: index, section: 0)
                if let cell = self.item(at: path) as? EssentialCell {
                    configure(cell, item: item)
                }
            }
            return
        }
        applyAnimatedDiff(items)
        if !Motion.animates(self) && !Motion.crossFades(self) {
            // A window can go offscreen during an exit. Finish those departures now;
            // the per-ID token also makes their outstanding completions harmless.
            for (id, token) in tileGhosts {
                deleteTile(id: id, token: token)
            }
            layoutSubtreeIfNeeded()
            if source.items.isEmpty {
                removeRetainedBadges(in: self)
            }
        }
    }

    func updateFavicon(_ image: NSImage?, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }),
              let cell = item(at: IndexPath(item: index, section: 0)) as? EssentialCell else { return }
        cell.setFavicon(image)
    }

    private func removeRetainedBadges(in host: NSView) {
        for child in host.subviews {
            if child is EssentialBadge {
                child.removeFromSuperview()
            } else {
                removeRetainedBadges(in: child)
            }
        }
    }

    /// The collection item currently representing `id`, laid out — never a recycled-away view.
    func representedCell(for id: UUID) -> EssentialCell? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        return item(at: IndexPath(item: index, section: 0)) as? EssentialCell
    }

    /// Only the named essential's spinner changes; another essential keeps its own state.
    func setLoading(tabID: UUID, progress: Double) {
        let active = progress > 0 && progress < 1
        guard let index = items.firstIndex(where: { $0.id == tabID }) else { return }
        (item(at: IndexPath(item: index, section: 0)) as? EssentialCell)?.setLoading(active)
    }

    func updateTitle(_ title: String, for id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].title = title
        source.items[index].title = title
        let path = IndexPath(item: index, section: 0)
        (item(at: path) as? EssentialCell)?.updateTitle(title)
    }

    func preferredHeight(for width: CGFloat) -> CGFloat {
        EssentialsMetrics.height(itemCount: items.count, width: width, collapsed: false)
    }

    func noteWidth(_ width: CGFloat) {
        guard flow.installMetrics(width: width) else { return }
        flow.invalidateLayout()
        needsLayout = true
    }

    override func layout() {
        // The collection view drops an invalidation raised while it is laying out, so
        // the tiles would keep the width they had when the sidebar was collapsed.
        // Place them from the metrics for the width this pass actually has.
        guard !inLayout else { return }
        inLayout = true
        let columns = max(1, EssentialsMetrics.columns(width: bounds.width, collapsed: false, itemCount: items.count))
        let finishLayout = laidOutColumns != nil && laidOutColumns != columns && Motion.crossFades(self)
            ? Motion.captureLayout(of: enclosingScrollView ?? self) : {}
        laidOutColumns = columns
        defer { finishLayout(); inLayout = false }
        let height = preferredHeight(for: bounds.width)
        if frame.height < height {
            setFrameSize(NSSize(width: frame.width, height: height))
        }
        if flow.installMetrics(width: bounds.width) {
            flow.invalidateLayout()
        }
        // Collection layout may commit frames before placeTiles runs. Retain the
        // old visual origins so a newly wrapped row can FLIP too.
        var previous: [ObjectIdentifier: (NSRect, NSPoint)] = [:]
        for index in items.indices {
            guard let tile = item(at: IndexPath(item: index, section: 0))?.view,
                  tile.frame.width > 0 else { continue }
            let tx = tile.layer.map { Motion.current($0, "transform.translation.x") } ?? 0
            let ty = tile.layer.map { Motion.current($0, "transform.translation.y") } ?? 0
            previous[ObjectIdentifier(tile)] = (tile.frame,
                NSPoint(x: tile.frame.minX + tx, y: tile.frame.minY + ty))
        }
        super.layout()
        placeTiles(previous: previous)
    }

    private func placeTiles(previous: [ObjectIdentifier: (NSRect, NSPoint)]) {
        let width = bounds.width
        guard width > 1, !items.isEmpty else { return }
        let size = EssentialsMetrics.itemSize(width: width, collapsed: false, itemCount: items.count)
        let columns = EssentialsMetrics.columns(width: width, collapsed: false, itemCount: items.count)
        let spacing = EssentialsMetrics.spacing
        for index in items.indices {
            guard let tile = item(at: IndexPath(item: index, section: 0))?.view else { continue }
            let column = index % columns
            let row = index / columns
            let x = CGFloat(column) * (size.width + spacing)
            let yFromTop = CGFloat(row) * (size.height + spacing)
            let y = isFlipped ? yFromTop : bounds.height - yFromTop - size.height
            let frame = NSRect(x: x, y: y, width: size.width, height: size.height)
            let old = previous[ObjectIdentifier(tile)]
            guard tile.frame != frame || (old != nil && old?.0 != frame) else { continue }
            let origin = old?.1 ?? tile.frame.origin
            let tx = origin.x - frame.minX
            let ty = origin.y - frame.minY
            guard Motion.finiteRect(frame), Motion.finite(tx, ty) else { continue }
            Motion.setFrame(tile, frame)
            guard old != nil, Motion.animates(self), let layer = tile.layer else { continue }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "tileFlipX")
            layer.removeAnimation(forKey: "tileFlipY")
            layer.setValue(tx, forKeyPath: "transform.translation.x")
            layer.setValue(ty, forKeyPath: "transform.translation.y")
            CATransaction.commit()
            SidebarMotion.flip(layer, "transform.translation.x", from: tx, key: "tileFlipX")
            SidebarMotion.flip(layer, "transform.translation.y", from: ty, key: "tileFlipY")
        }
    }

    private func applyAnimatedDiff(_ next: [SidebarModel.Item]) {
        var frames: [UUID: NSRect] = [:]
        for (index, item) in source.items.enumerated() {
            guard let tile = self.item(at: IndexPath(item: index, section: 0))?.view else { continue }
            var frame = tile.frame
            if let layer = tile.layer, layer.animationKeys()?.isEmpty == false {
                frame.origin.x += Motion.current(layer, "transform.translation.x")
                frame.origin.y += Motion.current(layer, "transform.translation.y")
            }
            if Motion.finiteRect(frame) { frames[item.id] = frame }
        }
        let nextIDs = Set(next.map(\.id))
        for item in next where tileGhosts[item.id] != nil {
            tileGhosts[item.id] = nil
            if let index = source.items.firstIndex(where: { $0.id == item.id }),
               let tile = self.item(at: IndexPath(item: index, section: 0))?.view {
                revive(tile)
            }
        }
        var departures: [(NSView?, UUID, Int)] = []
        for (index, item) in source.items.enumerated() where !nextIDs.contains(item.id) && tileGhosts[item.id] == nil {
            let token = tileGeneration.next()
            tileGhosts[item.id] = token
            departures.append((self.item(at: IndexPath(item: index, section: 0))?.view, item.id, token))
        }
        // Collect cells first: a zero-duration completion may synchronously delete
        // an item and shift all the collection indexes.
        for (tile, id, token) in departures {
            if let tile { exitTile(tile, id: id, token: token) }
            else { deleteTile(id: id, token: token) }
        }
        var desired = next
        for item in source.items where tileGhosts[item.id] != nil && !desired.contains(where: { $0.id == item.id }) {
            let hint = source.items.firstIndex(where: { $0.id == item.id }) ?? desired.count
            desired.insert(item, at: min(hint, desired.count))
        }
        let fresh = Set(next.map(\.id)).subtracting(source.items.map(\.id))
        if Motion.crossFades(self) { Motion.crossFadeContents(of: self, duration: Motion.reduced) }
        morphTiles(to: desired)
        self.items = source.items
        layoutSubtreeIfNeeded()
        for id in fresh {
            guard let index = source.items.firstIndex(where: { $0.id == id }),
                  let tile = self.item(at: IndexPath(item: index, section: 0))?.view else { continue }
            enterTile(tile)
        }
        for (index, item) in source.items.enumerated() where !fresh.contains(item.id) && tileGhosts[item.id] == nil {
            guard let old = frames[item.id], let tile = self.item(at: IndexPath(item: index, section: 0))?.view else { continue }
            let dx = old.minX - tile.frame.minX
            let dy = old.minY - tile.frame.minY
            guard Motion.finite(dx, dy), Motion.animates(self), abs(dx) > 0.5 || abs(dy) > 0.5, let layer = tile.layer else { continue }
            tile.wantsLayer = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "tileFlipX")
            layer.removeAnimation(forKey: "tileFlipY")
            layer.setValue(dx, forKeyPath: "transform.translation.x")
            layer.setValue(dy, forKeyPath: "transform.translation.y")
            CATransaction.commit()
            SidebarMotion.flip(layer, "transform.translation.x", from: dx, key: "tileFlipX")
            SidebarMotion.flip(layer, "transform.translation.y", from: dy, key: "tileFlipY")
        }
        for (index, item) in source.items.enumerated() where tileGhosts[item.id] == nil {
            if let cell = self.item(at: IndexPath(item: index, section: 0)) as? EssentialCell {
                configure(cell, item: item)
            }
        }
    }

    private func morphTiles(to desired: [SidebarModel.Item]) {
        for (index, want) in desired.enumerated() {
            if source.items.indices.contains(index), source.items[index].id == want.id { continue }
            if let from = source.items.firstIndex(where: { $0.id == want.id }) {
                moveTile(from: from, to: index)
            } else {
                insertTile(want, at: index)
            }
        }
        // Identity operations don't update the retained cells' selection/title payloads.
        source.items = desired
    }

    private func moveTile(from: Int, to: Int) {
        var updated = source.items
        let item = updated.remove(at: from)
        updated.insert(item, at: to)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            self.performBatchUpdates({
                self.source.items = updated
                self.moveItem(at: IndexPath(item: from, section: 0), to: IndexPath(item: to, section: 0))
            }, completionHandler: nil)
        }
    }

    private func insertTile(_ item: SidebarModel.Item, at index: Int) {
        var updated = source.items
        updated.insert(item, at: index)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            self.performBatchUpdates({
                self.source.items = updated
                self.insertItems(at: [IndexPath(item: index, section: 0)])
            }, completionHandler: nil)
        }
    }

    private func deleteTile(id: UUID, token: Int) {
        guard tileGhosts[id] == token, let index = source.items.firstIndex(where: { $0.id == id }) else { return }
        tileGhosts[id] = nil
        let survivors = source.items.filter { $0.id != id && tileGhosts[$0.id] == nil }
        var frames: [UUID: NSRect] = [:]
        for item in survivors {
            guard let tile = representedCell(for: item.id)?.view else { continue }
            var frame = tile.frame
            if let layer = tile.layer {
                frame.origin.x += Motion.current(layer, "transform.translation.x")
                frame.origin.y += Motion.current(layer, "transform.translation.y")
            }
            if Motion.finiteRect(frame) { frames[item.id] = frame }
        }
        if Motion.crossFades(self) { Motion.crossFadeContents(of: self, duration: Motion.reduced) }
        var updated = source.items
        updated.remove(at: index)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            self.performBatchUpdates({
                self.source.items = updated
                self.deleteItems(at: [IndexPath(item: index, section: 0)])
            }, completionHandler: nil)
        }
        items = source.items
        onHeightChange?()
        layoutSubtreeIfNeeded()
        if Motion.animates(self) {
            for item in survivors {
                guard let old = frames[item.id], let tile = representedCell(for: item.id)?.view,
                      let layer = tile.layer else { continue }
                SidebarMotion.flip(layer, "transform.translation.x", from: old.minX - tile.frame.minX, key: "tileFlipX")
                SidebarMotion.flip(layer, "transform.translation.y", from: old.minY - tile.frame.minY, key: "tileFlipY")
            }
        }
    }

    private func enterTile(_ tile: NSView) {
        tile.wantsLayer = true
        guard let layer = tile.layer else { return }
        let alpha: CGFloat = 1
        if !Motion.animates(self) && !Motion.crossFades(self) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DIdentity
            tile.alphaValue = alpha
            layer.opacity = Float(alpha)
            CATransaction.commit()
            return
        }
        if Motion.crossFades(self) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tile.alphaValue = 0
            layer.opacity = 0
            CATransaction.commit()
            SidebarMotion.fade(tile, to: alpha, duration: Motion.reduced)
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let anchor = layer.anchorPoint
        layer.position.x += (0.5 - anchor.x) * layer.bounds.width
        layer.position.y += (0.5 - anchor.y) * layer.bounds.height
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.setValue(0.85, forKeyPath: "transform.scale")
        layer.opacity = 0
        tile.alphaValue = 0
        CATransaction.commit()
        Motion.move(layer, "transform.scale", to: 1, Motion.chrome, key: "tileScale")
        SidebarMotion.fade(tile, to: alpha, duration: Motion.chrome.duration)
    }

    private func exitTile(_ tile: NSView, id: UUID, token: Int) {
        // Keep the outgoing visual, but only a live tile may answer ID lookup.
        // Reconciliation restores the identifier if this departure is reversed.
        tile.identifier = nil
        tile.wantsLayer = true
        guard let layer = tile.layer else {
            deleteTile(id: id, token: token)
            return
        }
        if !Motion.animates(self) && !Motion.crossFades(self) {
            deleteTile(id: id, token: token)
            return
        }
        if Motion.crossFades(self) {
            SidebarMotion.fade(tile, to: 0, duration: Motion.reduced) { [weak self] in
                self?.deleteTile(id: id, token: token)
            }
            return
        }
        let scale = Motion.current(layer, "transform.scale")
        if scale < 0.01 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.setValue(1, forKeyPath: "transform.scale")
            CATransaction.commit()
        }
        Motion.move(layer, "transform.scale", to: 0.85, Motion.chrome, key: "tileScale")
        SidebarMotion.fade(tile, to: 0, duration: Motion.chrome.duration) { [weak self] in
            guard let self, self.tileGhosts[id] == token else { return }
            self.deleteTile(id: id, token: token)
        }
    }

    private func revive(_ tile: NSView) {
        tile.wantsLayer = true
        guard let layer = tile.layer else { return }
        if Motion.animates(self) {
            Motion.move(layer, "transform.scale", to: 1, Motion.chrome, key: "tileScale")
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "tileScale")
            layer.setValue(1, forKeyPath: "transform.scale")
            CATransaction.commit()
        }
        SidebarMotion.fade(tile, to: 1, duration: Motion.chrome.duration)
    }

    fileprivate func accentColor() -> NSColor { accent }

    fileprivate func configure(_ cell: EssentialCell, item: SidebarModel.Item) {
        cell.apply(item, favicon: faviconForItem?(item.id), accent: accent)
        if tileGhosts[item.id] != nil {
            cell.view.identifier = nil
        }
        let progress = loadingProgressForItem?(item.id) ?? 0
        cell.setLoading(progress > 0 && progress < 1)
        cell.onSelect = { [weak self] id in self?.onSelect?(id) }
        cell.onClose = { [weak self] id in self?.onClose?(id) }
        cell.onDragState = { [weak self] active in self?.onDragState?(active) }
        cell.onArrow = { [weak self] key in
            guard let self, let index = self.items.firstIndex(where: { $0.id == item.id }) else { return }
            let columns = EssentialsMetrics.columns(width: self.bounds.width, collapsed: false, itemCount: self.items.count)
            let delta = key == 123 ? -1 : key == 124 ? 1 : key == 125 ? columns : -columns
            guard self.items.indices.contains(index + delta) else { return }
            let path = IndexPath(item: index + delta, section: 0)
            self.scrollToItems(at: [path], scrollPosition: .nearestVerticalEdge)
            self.layoutSubtreeIfNeeded()
            guard let target = self.representedCell(for: self.items[index + delta].id) else { return }
            target.view.scrollToVisible(target.view.bounds)
            self.window?.makeFirstResponder(target.view)
        }
        cell.menuProvider = { [weak self] in
            guard let self else { return nil }
            let current = self.items.first { $0.id == item.id } ?? item
            return self.contextMenu?(current)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let indexPath = indexPathForItem(at: point), items.indices.contains(indexPath.item) else {
            return nil
        }
        return contextMenu?(items[indexPath.item])
    }
}

@MainActor
private final class EssentialSource: NSObject, NSCollectionViewDataSource {
    weak var owner: EssentialsGridView?
    var items: [SidebarModel.Item] = []

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: EssentialCell.reuseID, for: indexPath)
        guard let cell = cell as? EssentialCell else { return cell }
        let item = items[indexPath.item]
        owner?.configure(cell, item: item)
        return cell
    }
}

final class EssentialCell: NSCollectionViewItem {
    static let reuseID = NSUserInterfaceItemIdentifier("essential")
    var onSelect: ((UUID) -> Void)?
    var onClose: ((UUID) -> Void)? {
        didSet {
            badge.onClose = { [weak self] in
                guard let self, let id = self.itemID else { return }
                self.onClose?(id)
            }
        }
    }
    var onDragState: ((Bool) -> Void)? { didSet { badge.onDragState = onDragState } }
    var menuProvider: (() -> NSMenu?)? {
        didSet { badge.menuProvider = menuProvider }
    }
    /// Set at configure; nil only before the first item is bound.
    private(set) var itemID: UUID?
    private let badge = EssentialBadge()
    var onArrow: ((UInt16) -> Void)? { didSet { badge.onArrow = onArrow } }

    override func loadView() {
        view = badge
        badge.onPress = { [weak self] in
            guard let self, let itemID = self.itemID else { return }
            self.onSelect?(itemID)
        }
    }

    func apply(_ item: SidebarModel.Item, favicon: NSImage?, accent: NSColor) {
        let first = itemID == nil
        let targetAlpha: CGFloat = 1
        if !first, badge.marksSelected != item.isSelected || !badge.accent.isEqual(accent) {
            Motion.crossFadeContents(of: badge, duration: Motion.crossFades(badge) ? Motion.reduced : Motion.crossFade)
        }
        itemID = item.id
        badge.tabID = item.id
        badge.monogram = item.faviconKey.isEmpty ? item.monogram : item.faviconKey
        badge.marksSelected = item.isSelected
        badge.iconAlpha = item.isLoaded ? 1 : 0.55
        if first || (!Motion.animates(badge) && !Motion.crossFades(badge)) {
            badge.alphaValue = targetAlpha
        } else if abs(badge.alphaValue - targetAlpha) > 0.001 {
            SidebarMotion.fade(badge, to: targetAlpha, duration: Motion.crossFade)
        }
        badge.setAccessibilitySelected(item.isSelected)
        badge.favicon = favicon
        badge.accent = accent
        badge.toolTip = item.title
        badge.setAccessibilityLabel(item.title)
        badge.setAccessibilityValue(item.isSelected ? "Selected" : (item.isLoaded ? "" : "Asleep"))
        badge.identifier = NSUserInterfaceItemIdentifier("essential.\(item.id.uuidString)")
        if item.isSelected { badge.dismissHover() }
        badge.needsDisplay = true
    }

    func setFavicon(_ image: NSImage?) {
        badge.favicon = image
    }

    func updateTitle(_ title: String) {
        badge.toolTip = title
        badge.setAccessibilityLabel(title)
    }

    /// Test seam: whether this cell's own spinner is on.
    var isLoading: Bool { badge.loading }

    func setLoading(_ loading: Bool) {
        badge.loading = loading
    }

    override func prepareForReuse() {
        // Cells are reused across essentials; a spinner belongs to one id only.
        itemID = nil
        view.identifier = nil
        setLoading(false)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for key in ["tileScale", "tileFlipX", "tileFlipY", "sidebarFade", "rain.crossFade"] {
            view.layer?.removeAnimation(forKey: key)
        }
        view.layer?.transform = CATransform3DIdentity
        view.alphaValue = 1
        view.layer?.opacity = 1
        CATransaction.commit()
        super.prepareForReuse()
    }

    override func mouseDown(with event: NSEvent) {
        view.window?.makeFirstResponder(badge)
        badge.performClick(nil)
    }
}

/// Essential tile as a real button so Space, Return, and the accessibility press work.
final class EssentialBadge: NSButton {
    var monogram = "•" {
        didSet { monogramField.monogram = monogram }
    }
    var marksSelected = false { didSet { needsLayout = true } }
    var iconAlpha: CGFloat = 1 { didSet { needsLayout = true } }
    var favicon: NSImage? {
        didSet {
            guard favicon !== oldValue else { return }
            iconView.wantsLayer = true
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            iconView.image = favicon
            iconView.contentTintColor = favicon === SidebarSiteIcon.globe ? .secondaryLabelColor : nil
            needsLayout = true
        }
    }
    var accent: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    var loading = false {
        didSet {
            guard loading != oldValue else { return }
            Motion.crossFadeContents(of: self, duration: Motion.crossFades(self) ? Motion.reduced : Motion.crossFade)
            if loading {
                spinner.startAnimation(nil)
            } else {
                spinner.stopAnimation(nil)
            }
            needsLayout = true
        }
    }
    var onPress: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    private var hovering = false
    private let selectionWash = CALayer()
    private let pressPlate = ArcRowPlate()
    private let plate = ArcRowPlate()
    private let iconView = NSImageView()
    private let monogramField = MonogramView()
    private let spinner = NSProgressIndicator()
    private var tracking: NSTrackingArea?

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        selectionWash.zPosition = -1
        layer?.addSublayer(selectionWash)
        isBordered = false
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        title = ""
        target = self
        action = #selector(press(_:))
        refusesFirstResponder = false
        focusRingType = .default
        pressPlate.radius = ChromeTokens.Arc.tileRadius
        pressPlate.setAccessibilityElement(false)
        plate.radius = ChromeTokens.Arc.tileRadius
        iconView.imageScaling = .scaleProportionallyDown
        iconView.imageAlignment = .alignCenter
        monogramField.drawsBackground = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        addSubview(plate)
        addSubview(pressPlate)
        addSubview(iconView)
        addSubview(monogramField)
        addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("EssentialBadge is created in code")
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {}

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dark = SidebarAppearance.isDark
            ArcSelectionPaint.update(selectionWash, frame: bounds, radius: ChromeTokens.Arc.tileRadius,
                fill: marksSelected ? ChromeTokens.Arc.tileLive.color(dark: dark) : ChromeTokens.Arc.tileRest(dark: dark),
                shadow: marksSelected ? ChromeTokens.Arc.rowSelectionShadow(dark: dark) : nil)
        }
        iconView.alphaValue = iconAlpha
        monogramField.alphaValue = iconAlpha
        let wash = bounds
        Motion.setFrame(plate, wash)
        Motion.setFrame(pressPlate, wash)
        let side = ChromeTokens.Arc.tileFavicon
        Motion.setFrame(iconView, NSRect(
            x: (bounds.width - side) / 2,
            y: (bounds.height - side) / 2,
            width: side,
            height: side
        ))
        Motion.setFrame(monogramField, bounds)
        let spinnerSide = ChromeTokens.faviconRow
        Motion.setFrame(spinner, NSRect(
            x: (bounds.width - spinnerSide) / 2,
            y: (bounds.height - spinnerSide) / 2,
            width: spinnerSide,
            height: spinnerSide
        ))
        // Missing icons and in-flight lookups share the site fallback.
        iconView.isHidden = favicon == nil || favicon === SidebarSiteIcon.globe || loading
        monogramField.isHidden = (favicon != nil && favicon !== SidebarSiteIcon.globe) || loading
        spinner.isHidden = !loading
    }

    override var focusRingMaskBounds: NSRect { Motion.inset(bounds, dx: 1, dy: 1) }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: focusRingMaskBounds,
            xRadius: ChromeTokens.Arc.tileRadius,
            yRadius: ChromeTokens.Arc.tileRadius
        ).fill()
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

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        guard !marksSelected else { return }
        plate.showImmediately()
    }

    func dismissHover() {
        hovering = false
        plate.hideAnimated()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        plate.hideAnimated()
    }

    var tabID: UUID?
    var onClose: (() -> Void)?
    var onDragState: ((Bool) -> Void)?

    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { onClose?() } else { super.otherMouseUp(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard isEnabled, let window, let tabID else { return }
        pressPlate.showImmediately()
        defer {
            pressPlate.hideAnimated()
            if !hovering || marksSelected { plate.hideAnimated() }
        }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp {
                hovering = bounds.contains(convert(next.locationInWindow, from: nil))
                if hovering { performClick(nil) }
                return
            }
            let distance = hypot(next.locationInWindow.x - event.locationInWindow.x, next.locationInWindow.y - event.locationInWindow.y)
            guard distance >= 4 else { continue }
            let payload = NSPasteboardItem()
            payload.setString(tabID.uuidString, forType: TabDrag.pasteboardType)
            let item = NSDraggingItem(pasteboardWriter: payload)
            item.setDraggingFrame(bounds, contents: favicon)
            onDragState?(true)
            beginDraggingSession(with: [item], event: next, source: self)
            return
        }
    }

    var onArrow: ((UInt16) -> Void)?
    override func keyDown(with event: NSEvent) {
        if [123, 124, 125, 126].contains(event.keyCode) { onArrow?(event.keyCode); return }
        if event.keyCode == 36 || event.keyCode == 49 { onPress?(); return }
        super.keyDown(with: event)
    }

    @objc private func press(_ sender: Any?) { onPress?() }
}

/// Shown only while a favorite is dragged onto a profile that has no essentials.
/// At rest the grid is absent; this well is hidden and takes no space.
final class EssentialDropTarget: NSView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: ChromeTokens.Arc.tileHeight)
    }

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityIdentifier("essentials.dropTarget")
        setAccessibilityLabel("Pin Tab")
        setContentHuggingPriority(.required, for: .vertical)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("EssentialDropTarget is created in code")
    }

    override func draw(_ dirtyRect: NSRect) {
        ChromeTokens.Arc.tileRest(dark: SidebarAppearance.isDark).setFill()
        NSBezierPath(
            roundedRect: Motion.inset(bounds, dx: ChromeTokens.Arc.rowInset, dy: 0),
            xRadius: ChromeTokens.Arc.tileRadius,
            yRadius: ChromeTokens.Arc.tileRadius
        ).fill()
    }
}

// The same internal tab payload supports grid reorder and returning a tile to a space.
extension EssentialBadge: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .move }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) { onDragState?(false) }
}
