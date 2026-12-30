// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import SwiftUI

/// What the pages need from the window controller: the same state, callbacks and models the
/// old panes took, so every setting keeps its behaviour (`mac-settings-redesign` D2).
@MainActor
struct SettingsPageContext {
    let state: SettingsPanelState
    let callbacks: SettingsCallbacks
    let appearanceSettings: BrowserAppearanceSettings
    let canInteract: () -> Bool
    let websiteData: WebsiteDataController
    let passwords: PasswordsViewModel
    let agents: AgentBridge?
    let agentProfiles: () -> [(id: UUID, name: String)]
    let shortcuts: SettingsShortcutsModel
}

/// The page beside the sidebar. One page is mounted at a time, so leaving Passwords still
/// locks it (D1).
struct SettingsDetailView: View {
    let navigation: SettingsNavigation
    let context: SettingsPageContext

    var body: some View {
        SettingsPageView(page: navigation.page, context: context)
            .id(navigation.page)
            .environment(navigation)
    }
}

private struct SettingsPageView: View {
    let page: SettingsPage
    let context: SettingsPageContext

    var body: some View {
        switch page {
        case .general:
            GeneralSettingsPage(state: context.state, callbacks: context.callbacks)
        case .appearance:
            AppearanceSettingsPage(appearanceSettings: context.appearanceSettings, canInteract: context.canInteract,
                                   state: context.state, callbacks: context.callbacks)
        case .tabs:
            TabsSettingsPage()
        case .downloads:
            DownloadsSettingsPage(state: context.state, callbacks: context.callbacks)
        case .passwords:
            PasswordsSettingsPane(model: context.passwords)
        case .privacy:
            PrivacySettingsPage(state: context.state, websiteData: context.websiteData, callbacks: context.callbacks,
                                profiles: context.agentProfiles, canInteract: context.canInteract)
        case .shortcuts:
            ShortcutsSettingsPage(model: context.shortcuts, callbacks: context.callbacks)
        case .agents:
            if let agents = context.agents {
                AgentsSettingsPane(bridge: agents, profiles: context.agentProfiles, canInteract: context.canInteract)
            }
        case .developer:
            DeveloperSettingsPage(canInteract: context.canInteract)
        }
    }
}

private struct GeneralSettingsPage: View {
    @Bindable var autoplay = BrowserAutoplaySettings.shared
    @Bindable var state: SettingsPanelState
    let callbacks: SettingsCallbacks

    var body: some View {
        SettingsPane(.general) {
            Section {
                // The status is the row's subtitle and the button stays trailing on the same line.
                LabeledContent {
                    if !state.isDefaultBrowser {
                        Button("Make Default…", action: callbacks.onMakeDefault)
                            .disabled(state.settingDefaultBrowser)
                    }
                } label: {
                    SettingsLabel(.defaultBrowser, help: state.defaultBrowserLabel)
                }
                .settingsAnchor(.defaultBrowser)

                Picker(selection: Binding(
                    get: { state.engine },
                    set: { callbacks.onSelect($0) }
                )) {
                    ForEach(SearchEngine.allCases, id: \.self) { engine in
                        Text(engine.displayName).tag(engine)
                    }
                } label: {
                    SettingsLabel(.searchEngine, help: "Used when you search from the Address Field.")
                }
                .accessibilityIdentifier("searchEnginePicker")
                .accessibilityLabel("Search engine")
                .id(state.revision)
                .settingsAnchor(.searchEngine)
            }

            Section("Websites") {
                Toggle(isOn: $autoplay.allowSound) {
                    SettingsLabel(.autoplaySound, help: "Applies to new tabs.")
                }
                .accessibilityIdentifier("allowAutoplaySound")
                .settingsAnchor(.autoplaySound)
            }
        }
    }
}

private struct AppearanceSettingsPage: View {
    let appearanceSettings: BrowserAppearanceSettings
    let canInteract: () -> Bool
    @Bindable var state: SettingsPanelState
    let callbacks: SettingsCallbacks

    var body: some View {
        SettingsPane(.appearance) {
            Section {
                Picker(selection: Binding(
                    get: { state.appearance },
                    set: { callbacks.onSelectAppearance($0) }
                )) {
                    ForEach(BrowserAppearanceSettings.Appearance.allCases, id: \.self) { appearance in
                        Text(appearance.displayName).tag(appearance)
                    }
                } label: {
                    SettingsLabel(.appearance)
                }
                .accessibilityIdentifier("appearancePicker")
                .accessibilityLabel("Appearance")
                .id("appearance-\(state.revision)")
                .settingsAnchor(.appearance)

                Picker(selection: Binding(
                    get: { state.sidebarSide },
                    set: { callbacks.onSelectSidebarSide($0) }
                )) {
                    ForEach(BrowserAppearanceSettings.SidebarSide.allCases, id: \.self) { side in
                        Text(side.displayName).tag(side)
                    }
                } label: {
                    SettingsLabel(.sidebarSide)
                }
                .accessibilityIdentifier("sidebarSidePicker")
                .accessibilityLabel("Sidebar side")
                .id("sidebarSide-\(state.revision)")
                .settingsAnchor(.sidebarSide)

                Picker(selection: Binding(
                    get: { state.newTabStyle },
                    set: { callbacks.onSelectNewTabStyle($0) }
                )) {
                    ForEach(BrowserAppearanceSettings.NewTabStyle.allCases, id: \.self) { style in
                        Text(style.displayName).tag(style)
                    }
                } label: {
                    SettingsLabel(.newTab, help: "Address Field shows only the field; Start Page shows Favorites and suggestions.")
                }
                .accessibilityIdentifier("newTabStylePicker")
                .accessibilityLabel("New Tab")
                .id("newTabStyle-\(state.revision)")
                .settingsAnchor(.newTab)

                Picker(selection: Binding(
                    get: { state.motion },
                    set: { callbacks.onSelectMotion($0) }
                )) {
                    ForEach(BrowserAppearanceSettings.MotionPreference.allCases, id: \.self) { motion in
                        Text(motion.displayName).tag(motion)
                    }
                } label: {
                    SettingsLabel(.motion, help: "Match System follows Reduce Motion in System Settings ▸ Accessibility ▸ Display.")
                }
                .accessibilityIdentifier("motionPicker")
                .accessibilityLabel("Motion")
                .id("motion-\(state.revision)")
                .settingsAnchor(.motion)
            }

            Section("Websites") {
                WebsiteDarkModePickers(settings: appearanceSettings, canInteract: canInteract)
            }

            Section {
                AppIconPicker(settings: .shared, canInteract: canInteract)
            }
        }
    }
}

private struct WebsiteDarkModePickers: View {
    let settings: BrowserAppearanceSettings
    let canInteract: () -> Bool
    @State private var mode: BrowserAppearanceSettings.WebsiteDarkMode
    @State private var theme: String

    init(settings: BrowserAppearanceSettings, canInteract: @escaping () -> Bool) {
        self.settings = settings
        self.canInteract = canInteract
        _mode = State(initialValue: settings.websiteDarkMode)
        _theme = State(initialValue: settings.websiteDarkTheme)
    }

    var body: some View {
        Picker(selection: Binding(get: { mode }, set: {
            if canInteract() { settings.websiteDarkMode = $0 }
            mode = settings.websiteDarkMode
        })) {
            ForEach(BrowserAppearanceSettings.WebsiteDarkMode.allCases, id: \.self) { value in
                Text(value.displayName).tag(value)
            }
        } label: {
            SettingsLabel(.websiteDarkMode, help: "Match Appearance follows the Appearance setting above.")
        }
        .accessibilityIdentifier("websiteDarkModePicker")
        .settingsAnchor(.websiteDarkMode)
        Picker(selection: Binding(get: { theme }, set: {
            if canInteract() { settings.websiteDarkTheme = $0 }
            theme = settings.websiteDarkTheme
        })) {
            ForEach(WebsiteDarkTheme.all, id: \.id) { value in Text(value.name).tag(value.id) }
        } label: {
            SettingsLabel(.darkModeTheme)
        }
        .disabled(mode == .off)
        .accessibilityIdentifier("websiteDarkThemePicker")
        .settingsAnchor(.darkModeTheme)
        .onReceive(NotificationCenter.default.publisher(for: BrowserAppearanceSettings.didChange)) { _ in
            mode = settings.websiteDarkMode
            theme = settings.websiteDarkTheme
        }
    }
}

/// When tabs off screen sleep, and the sites that never do (mac-tab-sleep D3, D7).
private struct TabsSettingsPage: View {
    @Bindable var settings = TabSleepSettings.shared

    var body: some View {
        SettingsPane(.tabs) {
            Section {
                Picker(selection: $settings.timing) {
                    ForEach(TabSleepSettings.Timing.allCases, id: \.self) { timing in
                        Text(timing.displayName).tag(timing)
                    }
                } label: {
                    SettingsLabel(
                        .tabSleep,
                        help: "A sleeping tab frees its memory and loads again when you come back. Tabs playing sound, using the camera or microphone, or holding text you typed stay awake."
                    )
                }
                .accessibilityIdentifier("tabSleepPicker")
                .accessibilityLabel("Put inactive tabs to sleep")
                .settingsAnchor(.tabSleep)
            }

            Section {
                if settings.neverSleepSites.isEmpty {
                    Text("No sites")
                        .foregroundStyle(.secondary)
                        .settingsAnchor(.neverSleep)
                } else {
                    ForEach(Array(settings.neverSleepSites.enumerated()), id: \.element) { index, site in
                        LabeledContent(site) {
                            Button("Remove") { settings.setNeverSleeps(site, false) }
                                .accessibilityLabel("Remove \(site)")
                        }
                        .settingsAnchor(id: index == 0 ? SettingsEntry.neverSleep.id : "neverSleep-\(site)")
                    }
                }
            } header: {
                Text(SettingsEntry.neverSleep.title)
            } footer: {
                Text("Add one from a tab's menu: Never Sleep This Site.")
            }
        }
    }
}

private enum DownloadFolderMenu: Hashable {
    case downloads
    case custom
    case other
}

private struct DownloadsSettingsPage: View {
    @Bindable var state: SettingsPanelState
    let callbacks: SettingsCallbacks

    var body: some View {
        SettingsPane(.downloads) {
            Section {
                Picker(selection: Binding(
                    get: { state.downloadFolderName == nil ? DownloadFolderMenu.downloads : DownloadFolderMenu.custom },
                    set: { choice in
                        switch choice {
                        case .downloads:
                            callbacks.onUseDownloadsFolder()
                        case .other:
                            callbacks.onChooseDownloadFolder()
                        case .custom:
                            break
                        }
                    }
                )) {
                    Text("Downloads").tag(DownloadFolderMenu.downloads)
                    if let name = state.downloadFolderName {
                        Text(name).tag(DownloadFolderMenu.custom)
                    }
                    Text("Other…").tag(DownloadFolderMenu.other)
                } label: {
                    SettingsLabel(.downloadFolder)
                }
                .accessibilityIdentifier("downloadFolderPicker")
                .accessibilityLabel("Downloads folder")
                .id("download-folder-\(state.downloadFolderName ?? "")-\(state.revision)")
                .settingsAnchor(.downloadFolder)

                Toggle(isOn: Binding(
                    get: { state.askWhereToSave },
                    set: { callbacks.onAskWhereToSave($0) }
                )) {
                    SettingsLabel(.askWhereToSave, help: "When this is off, files save to the folder above.")
                }
                .accessibilityIdentifier("askWhereToSaveDownloads")
                .settingsAnchor(.askWhereToSave)
            }
        }
    }
}

private struct PrivacySettingsPage: View {
    @Bindable var state: SettingsPanelState
    var websiteData: WebsiteDataController
    let callbacks: SettingsCallbacks
    let profiles: () -> [(id: UUID, name: String)]
    let canInteract: () -> Bool

    var body: some View {
        SettingsPane(.privacy) {
            Section {
                Button(SettingsEntry.clearWebsiteData.title, action: callbacks.onClear)
                    .disabled(websiteData.isClearing)
                    .accessibilityIdentifier("clearWebsiteData")
                    .settingsAnchor(.clearWebsiteData)

                if websiteData.isClearing {
                    Text("Clearing website data…")
                        .font(.callout)
                        .accessibilityIdentifier("websiteDataStatus")
                } else if let notice = state.notice {
                    Text(notice)
                        .font(.callout)
                        .accessibilityIdentifier("websiteDataStatus")
                }
            } footer: {
                Text("Removes cookies and website storage from normal browsing. History, bookmarks, and private windows are kept.")
            }
            AlwaysVisitSection(profiles: profiles, canInteract: canInteract)
            Section {
                Link(SettingsEntry.privacyPolicy.title, destination: RainConfiguration.privacyPolicyURL)
                    .accessibilityIdentifier("privacyPolicy")
                    .settingsAnchor(.privacyPolicy)
            }
        }
    }
}

/// Websites whose certificate the person chose Always Visit for (mac-certificate-remember),
/// with Forget. Every profile's, named by profile when there is more than one.
private struct AlwaysVisitSection: View {
    let profiles: () -> [(id: UUID, name: String)]
    let canInteract: () -> Bool
    @State private var certificates: [RememberedCertificate] = []
    @State private var failed = false

    var body: some View {
        Section {
            if certificates.isEmpty {
                Text("None")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("alwaysVisit.empty")
            }
            ForEach(certificates) { certificate in
                AlwaysVisitRow(certificate: certificate, profileName: profileName(certificate)) {
                    guard canInteract() else { return }
                    failed = !CertificateExceptions.forget(certificate)
                    certificates = CertificateExceptions.allRememberedCertificates()
                }
            }
            if failed {
                Text("Rain couldn't forget that website. Try again.")
                    .font(.callout)
                    .accessibilityIdentifier("alwaysVisit.failed")
            }
        } header: {
            Text(SettingsEntry.alwaysVisit.title).settingsAnchor(.alwaysVisit)
        } footer: {
            Text("Rain opens these websites without a certificate warning, for the certificate each one showed when you chose Always Visit. After Forget, a website warns again the next time Rain connects to it.")
        }
        .onAppear { certificates = CertificateExceptions.allRememberedCertificates() }
        // Settings is its own window: Always Visit may be chosen while this page is open.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            certificates = CertificateExceptions.allRememberedCertificates()
        }
    }

    private func profileName(_ certificate: RememberedCertificate) -> String? {
        let all = profiles()
        guard all.count > 1 else { return nil }
        return all.first { $0.id == certificate.profileID }?.name
    }
}

private struct AlwaysVisitRow: View {
    let certificate: RememberedCertificate
    let profileName: String?
    let forget: () -> Void

    var body: some View {
        LabeledContent {
            Button("Forget", action: forget)
                .accessibilityIdentifier("alwaysVisit.forget.\(certificate.id)")
        } label: {
            Text(certificate.port == 443 ? certificate.host : "\(certificate.host):\(certificate.port)")
            Text(detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private var detail: String {
        var parts: [String] = [certificate.subject, certificate.remembered.formatted(date: .abbreviated, time: .omitted)]
        if let profileName { parts.append(profileName) }
        return parts.joined(separator: " · ")
    }
}

private struct DeveloperSettingsPage: View {
    @Bindable var settings = BrowserDevelopSettings.shared
    let canInteract: () -> Bool

    var body: some View {
        SettingsPane(.developer) {
            Section {
                Toggle(SettingsEntry.developMenu.title, isOn: Binding(
                    get: { settings.showMenu },
                    set: { if canInteract() { settings.showMenu = $0 } }
                ))
                .accessibilityIdentifier("showDevelopMenu")
                .settingsAnchor(.developMenu)

                // The Develop menu's Allow Web Inspection, here too. Rain
                // turns on WebKit's public inspection switch; an in-page Inspect Element would
                // need a private one.
                Toggle(isOn: Binding(
                    get: { settings.allowInspection },
                    set: { if canInteract() { settings.allowInspection = $0 } }
                )) {
                    SettingsLabel(.webInspection, help: "Lets Web Inspector attach to Rain's pages on this Mac.")
                }
                .accessibilityIdentifier("allowWebInspection")
                .settingsAnchor(.webInspection)
            }
        }
    }
}
