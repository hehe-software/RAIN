// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import UniformTypeIdentifiers

@MainActor
class LibraryCardItem: NSCollectionViewItem {
    var usesListLayout: Bool { false }
    let titleLabel = NSTextField(labelWithString: "")
    let secondaryLabel = NSTextField(labelWithString: "")
    let preview = NSImageView()
    let progress = NSProgressIndicator()
    private var thumbnailToken: UUID?
    private weak var thumbnails: LibraryThumbnailStore?
    private weak var favicons: SidebarFaviconStore?
    private var faviconListener: UUID?
    private var recordID: UUID?

    override func loadView() {
        let surface = LibraryItemSurface()
        surface.list = usesListLayout
        view = surface
        for child in [preview, titleLabel, secondaryLabel, progress] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        titleLabel.font = .systemFont(ofSize: usesListLayout ? ChromeTokens.Arc.rowFontSize : ChromeTokens.Arc.headerFontSize)
        titleLabel.maximumNumberOfLines = usesListLayout ? 1 : 2
        titleLabel.lineBreakMode = .byTruncatingTail
        secondaryLabel.font = .systemFont(ofSize: 11)
        secondaryLabel.textColor = .secondaryLabelColor
        secondaryLabel.lineBreakMode = .byTruncatingTail
        preview.imageScaling = .scaleProportionallyUpOrDown
        progress.style = .bar
        progress.minValue = 0; progress.maxValue = 1
        progress.controlSize = .small
        progress.setAccessibilityLabel("Downloading")
        if usesListLayout {
            secondaryLabel.alignment = .right
            titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            NSLayoutConstraint.activate([
                preview.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: ChromeTokens.Arc.rowIconX),
                preview.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                preview.widthAnchor.constraint(equalToConstant: ChromeTokens.Arc.rowFavicon), preview.heightAnchor.constraint(equalToConstant: ChromeTokens.Arc.rowFavicon),
                titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: ChromeTokens.Arc.rowTextX),
                titleLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: secondaryLabel.leadingAnchor, constant: -16),
                secondaryLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -ChromeTokens.Arc.rowIconX),
                secondaryLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                secondaryLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.4),
                progress.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                progress.trailingAnchor.constraint(equalTo: secondaryLabel.trailingAnchor),
                progress.bottomAnchor.constraint(equalTo: view.bottomAnchor), progress.heightAnchor.constraint(equalToConstant: 3)
            ])
        } else {
            NSLayoutConstraint.activate([
                preview.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
                preview.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
                preview.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
                preview.heightAnchor.constraint(equalToConstant: ChromeTokens.Arc.libraryPreviewHeight - 4),
                titleLabel.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 6),
                titleLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
                titleLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
                titleLabel.heightAnchor.constraint(lessThanOrEqualToConstant: ChromeTokens.Arc.rowHeight),
                secondaryLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                secondaryLabel.trailingAnchor.constraint(equalTo: titleLabel.trailingAnchor),
                secondaryLabel.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -9),
                progress.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
                progress.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
                progress.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
                progress.heightAnchor.constraint(equalToConstant: 3)
            ])
        }
    }

    override var isSelected: Bool {
        didSet { (view as? LibraryItemSurface)?.selected = isSelected }
    }

    func configure(_ item: LibraryItem, thumbnails: LibraryThumbnailStore, favicons: SidebarFaviconStore,
                   isCurrent: @escaping () -> Bool) {
        _ = view
        cancelImages()
        recordID = item.id
        self.thumbnails = thumbnails; self.favicons = favicons
        titleLabel.stringValue = item.title.isEmpty ? item.url.absoluteString : item.title
        secondaryLabel.stringValue = item.secondary
        view.setAccessibilityIdentifier(item.section == .bookmarks ? "bookmark.\(item.id.uuidString)" : "\(item.section.rawValue).\(item.id.uuidString)")
        view.setAccessibilityLabel(titleLabel.stringValue)
        view.setAccessibilityValue(item.section == .readingList ? (item.isRead ? "Read" : "Unread") : item.secondary)
        progress.isHidden = !item.isDownloading
        progress.isIndeterminate = item.progress == nil
        progress.doubleValue = item.progress ?? 0
        if item.isDownloading && item.progress == nil { progress.startAnimation(nil) } else { progress.stopAnimation(nil) }
        if item.section == .downloads {
            let type = UTType(filenameExtension: (item.title as NSString).pathExtension) ?? .data
            preview.image = NSWorkspace.shared.icon(for: type)
            if let file = item.file, !item.fileMissing {
                thumbnailToken = thumbnails.request(id: item.id, file: file) { [weak self] image in
                    guard let self, self.recordID == item.id, isCurrent(), let image else { return }
                    self.preview.image = image
                }
            }
        } else {
            let key = SidebarFaviconStore.key(for: item.url)
            preview.image = favicons.image(for: key) ?? SidebarSiteIcon.globe
            faviconListener = favicons.addListener { [weak self, weak favicons] changed in
                guard let self, changed == key, self.recordID == item.id, isCurrent() else { return }
                self.preview.image = favicons?.image(for: key) ?? SidebarSiteIcon.globe
            }
            favicons.resolve(pageURL: item.url, webView: nil, isDocumentCurrent: isCurrent)
        }
    }

    func cancelImages() {
        if let thumbnailToken { thumbnails?.cancel(thumbnailToken) }
        if let faviconListener { favicons?.removeListener(faviconListener) }
        thumbnailToken = nil; faviconListener = nil; recordID = nil
        progress.stopAnimation(nil)
    }

    override func prepareForReuse() { super.prepareForReuse(); cancelImages() }
}

@MainActor
private final class LibraryItemSurface: NSView {
    var list = false
    var selected = false { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rect = bounds.insetBy(dx: list ? ChromeTokens.Arc.rowInset : 1, dy: list ? 0 : 1)
        let radius = list ? ChromeTokens.Arc.rowRadius : ChromeTokens.Arc.libraryCardRadius
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if selected && list {
            NSGraphicsContext.saveGraphicsState()
            ChromeTokens.Arc.rowSelectionShadow(dark: dark)?.set()
            ChromeTokens.Arc.rowSelection(dark: dark).setFill(); path.fill()
            NSGraphicsContext.restoreGraphicsState()
        } else if selected {
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill(); path.fill()
            NSColor.controlAccentColor.setStroke(); path.lineWidth = 2; path.stroke()
        } else if !list {
            ChromeTokens.Arc.libraryCardFill(dark: dark).setFill(); path.fill()
        }
        if !list && !selected {
            NSColor.controlAccentColor.withAlphaComponent(0.04).setFill()
            NSBezierPath(roundedRect: NSRect(x: 6, y: 4, width: bounds.width - 12, height: ChromeTokens.Arc.libraryPreviewHeight - 4), xRadius: 6, yRadius: 6).fill()
        }
    }
}
