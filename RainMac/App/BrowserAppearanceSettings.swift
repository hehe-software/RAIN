// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import WebKit

/// App-wide appearance and sidebar placement, persisted in the per-process defaults
/// (`TestHostIsolation.defaults`: the user's defaults in production, an isolated
/// per-run suite in the XCTest host).
///
/// Every mutation posts `didChange` on `NotificationCenter.default` with the new
/// `Values` snapshot as the notification's `object`, so observers (for example the
/// window layout, which moves the sidebar) always see complete current state:
///
///     NotificationCenter.default.addObserver(
///         forName: BrowserAppearanceSettings.didChange, object: nil, queue: .main
///     ) { note in
///         guard let values = note.object as? BrowserAppearanceSettings.Values else { return }
///         // values.sidebarSide is the new side
///     }
///
/// A change to `appearance` also applies `NSApp.appearance` itself; the app only
/// calls `applyAppearance()` once at launch.
@MainActor
final class BrowserAppearanceSettings {
    enum Appearance: String, CaseIterable, Sendable {
        case system
        case light
        case dark

        var displayName: String {
            switch self {
            case .system: "System"
            case .light: "Light"
            case .dark: "Dark"
            }
        }

        /// Nil means follow the system.
        var nsAppearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    enum SidebarSide: String, CaseIterable, Sendable {
        case leading
        case trailing

        var displayName: String {
            switch self {
            case .leading: "Left"
            case .trailing: "Right"
            }
        }
    }

    /// What a blank New Tab shows (`mac-card-chrome` D4): the address field resting on the
    /// page, or the start page.
    enum NewTabStyle: String, CaseIterable, Sendable {
        case addressField
        case startPage

        var displayName: String {
            switch self {
            case .addressField: "Address Field"
            case .startPage: "Start Page"
            }
        }
    }

    enum MotionPreference: String, CaseIterable, Sendable {
        case system
        case full
        case reduced

        var displayName: String {
            switch self {
            case .system: "Match System"
            case .full: "Full"
            case .reduced: "Reduced"
            }
        }
    }

    enum WebsiteDarkMode: String, CaseIterable, Sendable {
        case off, matchAppearance, always
        var displayName: String {
            switch self { case .off: "Off"; case .matchAppearance: "Match Appearance"; case .always: "Always" }
        }
    }
    nonisolated static let defaultWebsiteDarkMode: WebsiteDarkMode = .matchAppearance
    static let websiteDarkModeKey = "browser_web_dark_mode"
    static let websiteDarkThemeKey = "browser_web_dark_theme"

    var websiteDarkMode: WebsiteDarkMode {
        get { WebsiteDarkMode(rawValue: defaults.string(forKey: Self.websiteDarkModeKey) ?? "") ?? Self.defaultWebsiteDarkMode }
        set {
            if newValue != websiteDarkMode {
                defaults.set(newValue.rawValue, forKey: Self.websiteDarkModeKey)
                if newValue != .off { DarkModeFixes.preload() }
                NotificationCenter.default.post(name: Self.didChange, object: values)
            }
            // Also when it was Off already: sites turned on since then go off too.
            if newValue == .off { SiteDarkMode.shared.endOnChoices() }
        }
    }
    var websiteDarkTheme: String {
        get { WebsiteDarkTheme.resolve(defaults.string(forKey: Self.websiteDarkThemeKey) ?? "dark").id }
        set {
            let id = WebsiteDarkTheme.resolve(newValue).id
            guard id != websiteDarkTheme else { return }
            defaults.set(id, forKey: Self.websiteDarkThemeKey)
            NotificationCenter.default.post(name: Self.didChange, object: values)
        }
    }

    /// The payload of every `didChange` notification: the full current state.
    struct Values: Equatable, Sendable {
        var appearance: Appearance
        var sidebarSide: SidebarSide
        var motion: MotionPreference
        var websiteDarkMode: WebsiteDarkMode = defaultWebsiteDarkMode
        var websiteDarkTheme: String = "dark"
        var newTabStyle: NewTabStyle = .addressField
    }

    /// Posted on `NotificationCenter.default` after any value changes.
    /// `object` is the new `Values`.
    static let didChange = Notification.Name("hehe.software.rain.mac.browserAppearanceSettings.didChange")

    static let appearanceKey = "browser_appearance"
    static let sidebarSideKey = "browser_sidebar_side"
    static let motionKey = "browser_motion"
    static let newTabStyleKey = "browser_new_tab_style"

    /// The instance the app and the Settings window share.
    static let shared = BrowserAppearanceSettings()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = TestHostIsolation.defaults) {
        self.defaults = defaults
    }

    var appearance: Appearance {
        get {
            Appearance(rawValue: defaults.string(forKey: Self.appearanceKey) ?? "") ?? .system
        }
        set {
            guard newValue != appearance else { return }
            defaults.set(newValue.rawValue, forKey: Self.appearanceKey)
            NSApp.appearance = newValue.nsAppearance
            NotificationCenter.default.post(name: Self.didChange, object: values)
        }
    }

    var sidebarSide: SidebarSide {
        get {
            SidebarSide(rawValue: defaults.string(forKey: Self.sidebarSideKey) ?? "") ?? .leading
        }
        set {
            guard newValue != sidebarSide else { return }
            defaults.set(newValue.rawValue, forKey: Self.sidebarSideKey)
            NotificationCenter.default.post(name: Self.didChange, object: values)
        }
    }

    var motion: MotionPreference {
        get {
            MotionPreference(rawValue: defaults.string(forKey: Self.motionKey) ?? "") ?? .system
        }
        set {
            guard newValue != motion else { return }
            defaults.set(newValue.rawValue, forKey: Self.motionKey)
            NotificationCenter.default.post(name: Self.didChange, object: values)
            // Reuse the system-change path so live chrome settles in-flight motion
            // and re-reads Rain's effective policy when its override changes.
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: NSWorkspace.shared
            )
        }
    }

    var newTabStyle: NewTabStyle {
        get { NewTabStyle(rawValue: defaults.string(forKey: Self.newTabStyleKey) ?? "") ?? .addressField }
        set {
            guard newValue != newTabStyle else { return }
            defaults.set(newValue.rawValue, forKey: Self.newTabStyleKey)
            NotificationCenter.default.post(name: Self.didChange, object: values)
        }
    }

    var values: Values {
        Values(appearance: appearance, sidebarSide: sidebarSide, motion: motion, websiteDarkMode: websiteDarkMode,
               websiteDarkTheme: websiteDarkTheme, newTabStyle: newTabStyle)
    }

    /// Applies the stored appearance to the whole app. Called once at launch;
    /// later changes apply from the `appearance` setter.
    func applyAppearance() {
        NSApp.appearance = appearance.nsAppearance
    }
}

/// Only workspace-owned tab views register here. Previews, Reader and Playlist do not.
@MainActor
@Observable
final class BrowserDevelopSettings {
    static let shared = BrowserDevelopSettings()
    static let didChange = Notification.Name("hehe.software.rain.mac.developSettings.didChange")
    static let showMenuKey = "browser_show_develop_menu"
    static let inspectionKey = "browser_allow_web_inspection"
    private let defaults: UserDefaults
    private let tabViews = NSHashTable<WKWebView>.weakObjects()

    var showMenu: Bool {
        didSet {
            defaults.set(showMenu, forKey: Self.showMenuKey)
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }
    var allowInspection: Bool {
        didSet {
            defaults.set(allowInspection, forKey: Self.inspectionKey)
            for view in tabViews.allObjects { view.isInspectable = allowInspection }
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }

    init(defaults: UserDefaults = TestHostIsolation.defaults) {
        self.defaults = defaults
        showMenu = defaults.bool(forKey: Self.showMenuKey)
        allowInspection = defaults.bool(forKey: Self.inspectionKey)
    }

    func registerTab(_ view: WKWebView) {
        tabViews.add(view)
        view.isInspectable = allowInspection
    }
}

/// Applies at tab creation; hidden Playlist recovery keeps its own playback policy.
@MainActor
@Observable
final class BrowserAutoplaySettings {
    static let shared = BrowserAutoplaySettings()
    static let allowSoundKey = "browser_allow_autoplay_sound"
    private let defaults: UserDefaults
    var allowSound: Bool {
        didSet { defaults.set(allowSound, forKey: Self.allowSoundKey) }
    }

    init(defaults: UserDefaults = TestHostIsolation.defaults) {
        self.defaults = defaults
        allowSound = defaults.bool(forKey: Self.allowSoundKey)
    }
}
