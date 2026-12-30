// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// The Settings ▸ Passwords page. It is the same grouped `Form` as every other page
/// (`mac-settings-redesign` D2), so the locked state reads as list content rather than a
/// floating placeholder in an empty window.
struct PasswordsSettingsPane: View {
    @Bindable var model: PasswordsViewModel
    @ObservedObject private var autoFillStatus = PasswordManagerStatus.shared

    var body: some View {
        SettingsPane(.passwords) {
            Section {
                LabeledContent(SettingsEntry.autoFill.title) {
                    PasswordManagerRow(status: autoFillStatus)
                }
                .settingsAnchor(.autoFill)
            } footer: {
                Text(autoFillStatus.explanation)
            }

            Section {
                Group {
                    if model.isUnlocked {
                        UnlockedPasswordsPane(model: model)
                    } else {
                        lockedState
                    }
                }
                .settingsAnchor(.savedPasswords)
            } header: {
                Text(SettingsEntry.savedPasswords.title)
            } footer: {
                Text("Passwords saved in Rain don't appear in the Passwords app.")
            }

            Section {
                Button(SettingsEntry.moveToRain.title) {
                    NotificationCenter.default.post(name: .rainShowMoveToRain, object: nil)
                }
                .accessibilityLabel("Move to Rain")
                .settingsAnchor(.moveToRain)
            } header: {
                Text("Import")
            } footer: {
                Text("Import passwords from Apple Passwords, another browser or a password manager, using its export file. Passkeys aren't imported.")
            }
        }
        .onDisappear { model.lock() }
    }

    /// The locked pane: the lock, its explanation and the Unlock button, all inside
    /// the "Passwords" section. Copy and the button's accessibility label are the
    /// ones the UI smoke test looks up.
    private var lockedState: some View {
        VStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.system(size: ChromeTokens.symbolHeader))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Passwords are locked")
                .font(.callout)
            Button("Unlock") { Task { await model.unlock() } }
                .accessibilityLabel("Unlock passwords")
                .disabled(model.isAuthenticating)
            if let notice = model.notice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

private struct UnlockedPasswordsPane: View {
    @Bindable var model: PasswordsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Search passwords", text: $model.search)
                .accessibilityLabel("Search passwords")
            List(selection: $model.selection) {
                ForEach(model.groups, id: \.host) { group in
                    Section(group.host) {
                        ForEach(group.logins) { login in
                            VStack(alignment: .leading) {
                                Text(login.origin.displayHost)
                                Text(login.username).foregroundStyle(.secondary)
                            }.tag(login.id)
                        }
                    }
                }
            }
            .frame(minHeight: 160)
            .accessibilityLabel("Saved passwords grouped by site")
            if let login = model.selected { PasswordDetail(model: model, login: login) }
            HStack {
                Button("Add Password…") { model.showEditor(editing: false) }.accessibilityLabel("Add password")
                Spacer()
                Button("Lock") { model.lock() }.accessibilityLabel("Lock passwords")
            }
            GroupBox("Never Saved") {
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(model.neverSaved, id: \.self) { origin in
                            HStack {
                                Text(origin.description)
                                Spacer()
                                Button("Remove") { model.removeNeverSave(origin) }
                                    .accessibilityLabel("Remove \(origin.displayHost) from Never Saved")
                            }
                        }
                        if model.neverSaved.isEmpty { Text("No websites").foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 65)
            }
            if model.synchronization != .unknown {
                // Rain can't tell whether iCloud Keychain is on: a synchronizable item saves either way.
                Text(model.synchronization == .iCloud
                     ? "Saved to iCloud Keychain. Syncs to your other devices when iCloud Keychain is on."
                     : "Saved on this Mac only")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct PasswordDetail: View {
    @Bindable var model: PasswordsViewModel
    let login: LoginSummary

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(login.origin.description)
                Text(login.username)
                Text(model.revealedPassword ?? "••••••••")
                    .textSelection(.disabled)
                    .accessibilityLabel(model.revealedPassword == nil ? "Password hidden" : "Password: \(model.revealedPassword!)")
                HStack {
                    Button(model.revealedPassword == nil ? "Show" : "Hide") {
                        if model.revealedPassword == nil { Task { await model.reveal() } }
                        else { model.hidePassword() }
                    }.accessibilityLabel(model.revealedPassword == nil ? "Show password for 30 seconds" : "Hide password")
                    Button("Copy") { Task { await model.copyPassword() } }.accessibilityLabel("Copy password")
                    Button("Edit…") { model.showEditor(editing: true) }.accessibilityLabel("Edit password")
                    Button("Delete…") { model.confirmDelete() }.accessibilityLabel("Delete password")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The AutoFill extension's status. It stays a plain value so the `Form` can
/// put it trailing on the row; the button appears only when there is an action.
private struct PasswordManagerRow: View {
    @ObservedObject var status: PasswordManagerStatus
    var body: some View {
        HStack(spacing: 8) {
            Text(status.description).foregroundStyle(.secondary)
            if status.isInstalled && status.isEnabled == false {
                Button("Open System Settings…") { status.openSystemSettings() }
                    .accessibilityLabel("Open AutoFill settings")
            }
        }
        .task { await status.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await status.refresh() }
        }
    }
}
