// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

@MainActor
final class LibraryListItem: LibraryCardItem {
    override var usesListLayout: Bool { true }
}

@MainActor
final class LibraryDayHeader: NSView, NSCollectionViewElement {
    let label = NSTextField(labelWithString: "")
    private var leading: NSLayoutConstraint!
    var textInset: CGFloat = ChromeTokens.Arc.headerTextX {
        didSet { leading.constant = textInset }
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = .systemFont(ofSize: ChromeTokens.Arc.headerFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: textInset)
        NSLayoutConstraint.activate([
            leading,
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("Created in code") }
}
