// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// A folder command from the sidebar (mac-sidebar-folders F7).
enum FolderCommand: Equatable {
    /// A new folder: holding these tabs (where the first was), or empty at the end, or
    /// inside another folder.
    case newFolder(holding: [UUID], inside: UUID?)
    case moveTabs([UUID], into: UUID)
    case removeFromFolder([UUID])
    case rename(UUID, String)
    case setFolded(UUID, Bool)
    case delete(UUID, closingTabs: Bool)
    /// A drop in the sidebar (F9): a tab, with its split partners, or a folder.
    case move(TabOutline.Ref, to: TabOutline.Spot)
    /// Picked tabs dragged together, in their order (slice 4).
    case movePicked([UUID], to: TabOutline.Spot)
    case setAllFolded(Bool)
    /// A drag across the line under the pinned rows (mac-session-pins D6): tabs let go above it
    /// become pinned rows before `before` (nil: last), in their order; a pinned row moves among them.
    case pinDropped([UUID], before: UUID?)
    /// A pinned row let go under the line becomes a tab there.
    case unpinDropped(UUID, to: TabOutline.Spot)

    /// Reordering tabs works in a private window too; it has no folders.
    var allowedInPrivate: Bool {
        let spot: TabOutline.Spot
        switch self {
        case let .move(.tab, to): spot = to
        case let .movePicked(_, to): spot = to
        default: return false
        }
        switch spot {
        case .before(.tab), .after(.tab), .top: return true
        default: return false
        }
    }
}

extension BrowserWorkspace {
    /// Runs a folder command in the session `controller` shows. Returns the folder a
    /// `newFolder` made, for the sidebar to rename in place.
    @discardableResult
    func performFolderCommand(_ command: FolderCommand, from controller: BrowserWindowController) throws -> TabFolder? {
        try requireCommand()
        guard owns(controller), let key = controller.spaceKey, !key.isPrivate || command.allowedInPrivate else { throw WorkspaceError.invalidSource }
        try refuseDeleting(key)
        // Also after a command that failed part way (a picked tab that couldn't pin): the
        // windows and the saved session follow whatever changed.
        defer {
            syncAll()
            scheduleTopologyChange()
        }
        var made: TabFolder?
        switch command {
        case let .newFolder(holding, inside):
            // A folder made inside a folded one opens it, so the new row can be named.
            if let inside { try catalog.setFolder(inside, folded: false) }
            made = try catalog.makeFolder(in: key, at: inside.map { .inside($0, nil) }, holding: holding)
        case let .moveTabs(tabs, folder):
            for tab in tabs { try catalog.moveTab(tab, intoFolder: folder) }
        case let .removeFromFolder(tabs):
            // Each goes right after its folder, so the last goes first and the order holds.
            for tab in tabs.reversed() { try catalog.removeTabFromFolder(tab) }
        case let .rename(folder, title):
            try catalog.renameFolder(folder, to: title)
        case let .setFolded(folder, folded):
            try catalog.setFolder(folder, folded: folded)
        case let .delete(folder, closingTabs):
            let held = try catalog.deleteFolder(folder, withContents: closingTabs)
            if closingTabs {
                for id in held { try closeTab(id, presenting: false) }
                try presentSelection(on: controller, spaceKey: key, closedID: nil, wasEssential: false, syncDisplay: false)
            }
        case let .move(item, spot):
            try catalog.move(item, to: spot, in: key)
        case let .movePicked(tabs, spot):
            try catalog.move(tabs: tabs, to: spot, in: key)
        case let .setAllFolded(folded):
            try catalog.setAllFolders(in: key, folded: folded)
        case let .pinDropped(tabs, before):
            for tab in tabs { try catalog.dropOnPinnedRows(tab, before: before, in: key) }
        case let .unpinDropped(tab, spot):
            try catalog.unpinDropped(tab, to: spot, in: key)
        }
        return made
    }
}
