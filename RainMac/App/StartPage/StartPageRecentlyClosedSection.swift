// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// Recently Closed: 3, 5 or 10 tabs with their titles (D6). Opening one opens a new tab, as
/// ⇧⌘T's History does.
struct StartPageRecentlyClosedSection: View {
    var model: StartPageModel
    var size: StartPageSize

    var body: some View {
        if model.recentlyClosed.isEmpty {
            StartPageEmptyLine(text: "Tabs you close show here.", model: model)
        } else {
            VStack(spacing: 0) {
                ForEach(model.recentlyClosed.prefix(size == .small ? 3 : size == .medium ? 5 : 10)) { item in
                    StartPageRow(title: item.title, subtitle: item.host, lit: model.matches(title: item.title, host: item.host),
                                 model: model, action: { model.openInNewTab(item.url) }) {
                        StartPageFavicon(url: item.url, model: model)
                    } trailing: { EmptyView() }
                    .startPageFocusRing(model, .closed(item.id), radius: ChromeTokens.Control.radius)
                    .contextMenu {
                        Button("Open in New Tab") { model.openInNewTab(item.url) }
                        Button("Open Here") { model.open(item.url) }
                    }
                }
            }
        }
    }
}
