// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Points a page's link actions at the window that shows it.
@MainActor
enum LinkCommandRouter {
    static func install(
        on session: BrowserSession,
        workspace: BrowserWorkspace,
        window: BrowserWindowController
    ) {
        session.onOpenLinkInNewTab = { [weak workspace, weak window] url in
            guard let workspace, let window else { return }
            workspace.openLinkInNewTab(url, from: window)
        }
        session.onOpenImageInNewTab = { [weak workspace, weak window] url in
            guard let workspace, let window else { return }
            if LinkCapture.isOpenable(url) {
                workspace.openLinkInNewTab(url, from: window)
            } else if LinkCapture.imageURL(url.absoluteString) != nil {
                do {
                    let target = try workspace.newTab(from: window)
                    target.presentImage(url)
                } catch { workspace.onFailure?(error) }
            }
        }
        session.onOpenLinkInNewWindow = { [weak workspace] url in
            guard let workspace else { return }
            Task { @MainActor in
                await workspace.openLinkInNewWindow(url)
            }
        }
        session.canOpenLinkInSplit = { [weak window] in window?.canCreateSplit == true && window?.canInteract?() != false }
        session.onOpenLinkInSplit = { [weak workspace, weak window, weak session] url in
            guard let workspace, let window, let session, !session.isPrivate else { return }
            try? workspace.selectTab(session.id)
            workspace.openInSplit(url, from: window)
        }
        session.onOpenLinkPreview = { [weak window] url in
            window?.openLinkPreview(url)
        }
        session.onAddLinkToReadingList = { [weak workspace, weak session] url, title in
            guard let workspace, let session, !session.isPrivate else { return }
            let profileID = session.browsingContext.profileID
            Task { @MainActor in
                _ = try? await workspace.library?.addToReadingList(
                    url: url,
                    title: title,
                    privacy: .normal,
                    profileID: profileID
                )
            }
        }
    }
}
