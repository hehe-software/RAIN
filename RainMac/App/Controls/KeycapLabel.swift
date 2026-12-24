// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// The quiet keycap (`mac-controls` D5) in SwiftUI: the AppKit `Keycap`'s measures and colours,
/// for the palette's chips, rows and footer.
struct KeycapLabel: View {
    var keys: String
    /// A slightly smaller cap that fits a 24 pt chip.
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let height = compact ? ChromeTokens.Control.keyHeight - 2 : ChromeTokens.Control.keyHeight
        Text(keys)
            .font(Font(ChromeTokens.Control.keyFont))
            .foregroundStyle(.secondary)
            .padding(.horizontal, ChromeTokens.Control.keyPadding)
            .frame(minWidth: height, minHeight: height, maxHeight: height)
            .background(RoundedRectangle(cornerRadius: ChromeTokens.Control.radiusKey, style: .continuous)
                .fill(Color(nsColor: ChromeTokens.Control.keyFill(dark: scheme == .dark))))
            .accessibilityHidden(true)
    }
}
