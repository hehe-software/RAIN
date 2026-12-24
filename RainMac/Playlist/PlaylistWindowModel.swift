// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

struct PlaylistFolderDeletion: Equatable, Sendable {
    var folderID: UUID
    var title: String
    /// Confirmation copy. Items return to the default folder.
    var message: String
}

/// Folder sidebar and row edits for the Playlist window.
/// Deleting a folder asks first. The default folder cannot be deleted.
@MainActor
@Observable
final class PlaylistWindowModel {
    let playlist: PlaylistModel
    var selectedItemID: UUID?
    var foldersFocused = false
    var selectedFolderID: UUID
    private(set) var pendingDeletion: PlaylistFolderDeletion?

    init(playlist: PlaylistModel) {
        self.playlist = playlist
        if playlist.folders.contains(where: { $0.id == PlaylistFolder.defaultID }) {
            selectedFolderID = PlaylistFolder.defaultID
        } else {
            selectedFolderID = playlist.folders.first?.id ?? PlaylistFolder.defaultID
        }
    }

    var visibleItems: [PlaylistItem] {
        playlist.items(in: selectedFolderID)
    }

    /// The footer count. The free limit is not part of it (F50/Q6): a bare "0 of 10"
    /// reads as a progress bar nobody asked for, and the limit belongs in the
    /// add flow's error.
    var allowanceLabel: String {
        switch playlist.totalCount {
        case 0: return "No videos"
        case 1: return "1 video"
        default: return "\(playlist.totalCount) videos"
        }
    }

    func createFolder(title: String) -> PlaylistFolder? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let folder = playlist.createFolder(title: trimmed) else { return nil }
        selectedFolderID = folder.id
        return folder
    }

    func renameFolder(id: UUID, title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, id != PlaylistFolder.defaultID else { return }
        playlist.renameFolder(id: id, title: trimmed)
    }

    /// Stores a confirmation and does not delete. Nil for the default folder and unknown ids.
    func proposeFolderDeletion(_ id: UUID) -> PlaylistFolderDeletion? {
        guard id != PlaylistFolder.defaultID,
              let folder = playlist.folders.first(where: { $0.id == id }) else {
            return nil
        }
        let proposal = PlaylistFolderDeletion(
            folderID: id,
            title: folder.title,
            message: "Items return to Playlist."
        )
        pendingDeletion = proposal
        return proposal
    }

    func cancelPendingDeletion() {
        pendingDeletion = nil
    }

    /// Deletes the folder named by `proposeFolderDeletion`. Items return to Playlist.
    func confirmPendingDeletion() {
        guard let pending = pendingDeletion else { return }
        pendingDeletion = nil
        guard pending.folderID != PlaylistFolder.defaultID else { return }
        let deleting = pending.folderID
        playlist.deleteFolder(id: deleting)
        if selectedFolderID == deleting {
            selectedFolderID = PlaylistFolder.defaultID
        }
    }

    func removeItem(_ id: UUID) {
        playlist.remove(id: id)
    }

    func moveItem(_ id: UUID, to folderID: UUID) {
        guard let item = playlist.item(id: id), item.folderID != folderID else { return }
        guard playlist.folders.contains(where: { $0.id == folderID }) else { return }
        playlist.move(id: id, to: folderID)
    }

    /// Moves `id` beside `target` inside `folderID`. Membership and order commit together.
    func moveItem(_ id: UUID, beside target: UUID, placeAfter: Bool, in folderID: UUID) {
        guard id != target, playlist.item(id: id) != nil else { return }
        guard playlist.folders.contains(where: { $0.id == folderID }) else { return }
        let destination = playlist.items(in: folderID).map(\.id).filter { $0 != id }
        guard destination.contains(target) else { return }
        playlist.place(id: id, beside: target, placeAfter: placeAfter, in: folderID)
    }
}
