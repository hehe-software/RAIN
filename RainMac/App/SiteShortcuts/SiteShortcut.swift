// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import Observation

/// A key combination for a site shortcut (`mac-site-shortcuts` D2): one Latin letter or digit
/// with ⌘ or ⌥, and optionally ⌃, or ⇧ with a letter.
struct KeyChord: Codable, Hashable, Sendable {
    /// The Latin letter or digit, lowercased: what the menu item's key equivalent holds.
    var key: String
    /// The key's ANSI position (`kVK_ANSI_…`): how a non-Latin layout matches it.
    var keyCode: UInt16
    private var flags: UInt

    static let allowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    init(key: String, keyCode: UInt16? = nil, modifiers: NSEvent.ModifierFlags) {
        self.key = key.lowercased()
        self.keyCode = keyCode ?? Self.ansiKeyCodes[self.key] ?? 0
        flags = modifiers.intersection(Self.allowedModifiers).rawValue
    }

    /// The combination a key-down event types, by the letter on a Latin layout and by the
    /// key's position otherwise. Nil for keys that aren't a letter or a digit.
    init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }
        let modifiers = Self.modifiers(of: event)
        let base = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if base.count == 1, let scalar = base.unicodeScalars.first, scalar.isASCII,
           CharacterSet.alphanumerics.contains(scalar) {
            self.init(key: base, keyCode: event.keyCode, modifiers: modifiers)
        } else if !base.isEmpty, !base.unicodeScalars.allSatisfy(\.isASCII), let key = Self.ansiKeys[event.keyCode] {
            // A non-Latin layout: the Latin letter at that position. A Latin layout's
            // punctuation key stays unrecordable, rather than naming a letter it doesn't type.
            self.init(key: key, keyCode: event.keyCode, modifiers: modifiers)
        } else {
            return nil
        }
    }

    var modifiers: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: flags) }
    var isDigit: Bool { key.first?.isNumber == true }

    /// "⌥A", in the system's modifier order.
    var glyphs: String { ShortcutCatalog.glyphs(key: key, modifiers: modifiers).joined() }

    /// "Option A", for VoiceOver.
    var spokenName: String {
        var words: [String] = []
        if modifiers.contains(.control) { words.append("Control") }
        if modifiers.contains(.option) { words.append("Option") }
        if modifiers.contains(.shift) { words.append("Shift") }
        if modifiers.contains(.command) { words.append("Command") }
        return (words + [key.uppercased()]).joined(separator: " ")
    }

    /// Whether `event` is this combination: by the letter when the layout types a Latin
    /// character, by the key's position when it doesn't (`nonLatinOnly` leaves Latin
    /// layouts to the menu, which matches them itself).
    func matches(_ event: NSEvent, nonLatinOnly: Bool = false) -> Bool {
        guard event.type == .keyDown, Self.modifiers(of: event) == modifiers,
              let base = event.charactersIgnoringModifiers?.lowercased(), !base.isEmpty else { return false }
        if base.unicodeScalars.allSatisfy(\.isASCII) {
            return !nonLatinOnly && base == key
        }
        return event.keyCode == keyCode
    }

    static func modifiers(of event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).intersection(allowedModifiers)
    }

    private static let ansiKeys: [UInt16: String] = [
        0: "a", 1: "s", 2: "d", 3: "f", 4: "h", 5: "g", 6: "z", 7: "x", 8: "c", 9: "v", 11: "b", 12: "q",
        13: "w", 14: "e", 15: "r", 16: "y", 17: "t", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
        25: "9", 26: "7", 28: "8", 29: "0", 31: "o", 32: "u", 34: "i", 35: "p", 37: "l", 38: "j", 40: "k",
        45: "n", 46: "m",
    ]
    private static let ansiKeyCodes: [String: UInt16] = Dictionary(uniqueKeysWithValues: ansiKeys.map { ($1, $0) })

    private enum CodingKeys: String, CodingKey { case key, keyCode, flags = "modifiers" }

    // The key and its modifiers name a combination; the position only helps a layout match it.
    static func == (lhs: KeyChord, rhs: KeyChord) -> Bool { lhs.key == rhs.key && lhs.flags == rhs.flags }
    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
        hasher.combine(flags)
    }
}

/// A website and the combination that opens it beside the current tab (`mac-site-shortcuts`).
struct SiteShortcut: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var address: URL
    var chord: KeyChord

    /// The site's name in menus and notices: its host without `www.`, and its path when that
    /// isn't `/`.
    var title: String { Self.title(of: address) }

    /// The address as its field shows it: without `https://` when typing it back bare gives
    /// `https://` again (not for a local host, mac-certificate-warnings), and without a lone
    /// trailing `/`.
    static func editableAddress(_ url: URL) -> String {
        var text = url.absoluteString
        if url.scheme?.lowercased() == "https",
           AddressResolver.schemeless(String(text.dropFirst("https://".count)))?.scheme == "https" {
            text.removeFirst("https://".count)
        }
        if url.path(percentEncoded: true) == "/", url.query == nil, url.fragment == nil, text.hasSuffix("/") { text.removeLast() }
        return text
    }

    static func title(of url: URL) -> String {
        let host = AddressResolver.hostForDisplay(url)
        var path = url.path(percentEncoded: false)
        while path.hasSuffix("/") { path.removeLast() }
        return path.isEmpty ? host : host + path
    }

    /// Whether `url` is this shortcut's site: the same host (`www.` aside), on its path or
    /// below it. A pane showing it counts as the shortcut's tab after a relaunch (D5).
    func covers(_ url: URL?) -> Bool {
        guard let url, AddressResolver.hostForDisplay(url).lowercased() == AddressResolver.hostForDisplay(address).lowercased() else {
            return false
        }
        var own = address.path(percentEncoded: false)
        while own.hasSuffix("/") { own.removeLast() }
        guard !own.isEmpty else { return true }
        let path = url.path(percentEncoded: false)
        return path == own || path.hasPrefix(own + "/")
    }
}

/// The site shortcuts, app-wide and kept across relaunches (D1): JSON in the app's defaults
/// (`TestHostIsolation.defaults`: an isolated suite in the XCTest host).
@MainActor
@Observable
final class SiteShortcutStore {
    static let shared = SiteShortcutStore()
    static let defaultsKey = "browser_site_shortcuts"
    static let didChange = Notification.Name("SiteShortcutStore.didChange")
    static let maximumCount = 100

    private struct Payload: Codable {
        var version: Int
        var items: [SiteShortcut]
    }

    private let defaults: UserDefaults
    private(set) var shortcuts: [SiteShortcut]

    init(defaults: UserDefaults = TestHostIsolation.defaults) {
        self.defaults = defaults
        // An unreadable or newer payload loads as none; it stays until the next save.
        if let data = defaults.data(forKey: Self.defaultsKey),
           let payload = try? JSONDecoder().decode(Payload.self, from: data), payload.version == 1 {
            var seen = Set<KeyChord>()
            shortcuts = payload.items.filter { SessionTab.isCommittedWebURL($0.address) && seen.insert($0.chord).inserted }
        } else {
            shortcuts = []
        }
    }

    func shortcut(_ id: UUID) -> SiteShortcut? { shortcuts.first { $0.id == id } }

    /// Adds or replaces the shortcut with this id; the caller has checked the rules.
    func save(_ shortcut: SiteShortcut) {
        if let index = shortcuts.firstIndex(where: { $0.id == shortcut.id }) {
            guard shortcuts[index] != shortcut else { return }
            shortcuts[index] = shortcut
        } else {
            guard shortcuts.count < Self.maximumCount else { return }
            shortcuts.append(shortcut)
        }
        persist()
    }

    func remove(_ id: UUID) {
        guard shortcuts.contains(where: { $0.id == id }) else { return }
        shortcuts.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(Payload(version: 1, items: shortcuts)) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }
}

/// Which combinations a site shortcut may use (D2, D4), and the notice for one it can't.
enum SiteShortcutRules {
    enum Refusal: Equatable {
        /// No ⌘ or ⌥ (a bare key, ⇧ alone, or ⌃ and a letter, which move the cursor in a field).
        case needsCommandOrOption
        /// ⇧ with a digit types another character, which the menu can't match.
        case shiftWithDigit
        /// A Rain menu item's shortcut.
        case menu(title: String)
        /// A shortcut macOS keeps.
        case system
        /// Another site shortcut's.
        case site(title: String)
    }

    /// The menu items' identifier prefix; the clash check and the read-only list skip them.
    static let menuIdentifierPrefix = "siteShortcut."

    /// Why `chord` can't be used, or nil when it can. `shortcutID` is the row being edited.
    @MainActor
    static func refusal(for chord: KeyChord, shortcutID: UUID?, shortcuts: [SiteShortcut], menu: NSMenu?) -> Refusal? {
        let modifiers = chord.modifiers
        guard !modifiers.isDisjoint(with: [.command, .option]) else { return .needsCommandOrOption }
        if chord.isDigit, modifiers.contains(.shift) { return .shiftWithDigit }
        if let title = menuTitle(using: chord, in: menu) ?? hiddenMenuChords[chord] { return .menu(title: title) }
        if systemChords.contains(chord) { return .system }
        if let other = shortcuts.first(where: { $0.chord == chord && $0.id != shortcutID }) { return .site(title: other.title) }
        return nil
    }

    static func message(for refusal: Refusal, chord: KeyChord) -> String {
        switch refusal {
        case .needsCommandOrOption: "Add ⌘ or ⌥."
        case .shiftWithDigit: "⇧ works only with a letter."
        case let .menu(title): "\(chord.glyphs) is used by \(title). Choose another."
        case .system: "\(chord.glyphs) is used by macOS. Choose another."
        case let .site(title): "\(chord.glyphs) already opens \(title). Choose another."
        }
    }

    /// The first menu item, anywhere in `menu`, whose shortcut is `chord`: hidden, disabled
    /// and alternate items count; site shortcut items don't.
    @MainActor
    static func menuTitle(using chord: KeyChord, in menu: NSMenu?) -> String? {
        guard let menu else { return nil }
        menu.delegate?.menuNeedsUpdate?(menu)
        for item in menu.items {
            if let submenu = item.submenu, let title = menuTitle(using: chord, in: submenu) { return title }
            guard !item.keyEquivalent.isEmpty,
                  item.identifier?.rawValue.hasPrefix(menuIdentifierPrefix) != true,
                  self.chord(of: item) == chord else { continue }
            let title = item.title.isEmpty ? menu.title : item.title
            // "Open File…" reads "Open File" in a sentence.
            return title.isEmpty ? "a menu command" : String(title.trimmingSuffix("…"))
        }
        return nil
    }

    /// A menu item's shortcut as a chord, when it is a letter or a digit.
    @MainActor
    static func chord(of item: NSMenuItem) -> KeyChord? {
        let key = item.keyEquivalent
        guard key.count == 1, let scalar = key.unicodeScalars.first, scalar.isASCII,
              CharacterSet.alphanumerics.contains(scalar) else { return nil }
        var modifiers = item.keyEquivalentModifierMask.intersection(KeyChord.allowedModifiers)
        // An uppercase letter as a key equivalent means Shift.
        if key != key.lowercased() { modifiers.insert(.shift) }
        return KeyChord(key: key, modifiers: modifiers)
    }

    /// Menu shortcuts that aren't always in the menu bar: the Develop menu's, which leaves the
    /// bar while it's switched off.
    static let hiddenMenuChords: [KeyChord: String] = [
        KeyChord(key: "r", modifiers: [.option, .shift, .command]): "Reload Page Ignoring Cache",
    ]

    /// Shortcuts macOS or every Mac app keeps that a letter or digit can make (D4); the
    /// rest (⌘Space, ⌘Tab, ⌘`, ⌥⌘Esc) can't be recorded at all.
    static let systemChords: Set<KeyChord> = [
        KeyChord(key: "d", modifiers: [.option, .command]), // Dock
        KeyChord(key: "d", modifiers: [.control, .command]), // Look Up
        KeyChord(key: "f", modifiers: [.control, .command]), // Full Screen
        KeyChord(key: "q", modifiers: [.control, .command]), // Lock Screen
        KeyChord(key: "q", modifiers: [.shift, .command]), // Log Out
        KeyChord(key: "q", modifiers: [.option, .shift, .command]),
        KeyChord(key: "h", modifiers: .command),
        KeyChord(key: "h", modifiers: [.option, .command]),
        KeyChord(key: "m", modifiers: .command),
        KeyChord(key: "q", modifiers: .command),
        KeyChord(key: "8", modifiers: [.option, .command]), // Zoom
        KeyChord(key: "8", modifiers: [.control, .option, .command]), // Invert Colours
        KeyChord(key: "a", modifiers: .command),
        KeyChord(key: "c", modifiers: .command),
        KeyChord(key: "v", modifiers: .command),
        KeyChord(key: "x", modifiers: .command),
        KeyChord(key: "z", modifiers: .command),
        KeyChord(key: "z", modifiers: [.shift, .command]),
    ]
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> Substring {
        hasSuffix(suffix) ? dropLast(suffix.count) : Substring(self)
    }
}
