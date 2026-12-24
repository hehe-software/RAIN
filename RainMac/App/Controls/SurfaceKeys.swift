// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// An ⌥-letter action on one of Rain's own surfaces (`mac-controls` D6), the owner's choice of
/// two-key shortcuts. The keycap, the tooltip and the handler read the same entry, so the
/// `mac-keyboard` registry can import this table and remap a key in one place.
struct SurfaceKey: Equatable, Sendable {
    enum Surface: Sendable { case tabOverview, palette, tabActivity, certificateWarning }

    let id: String
    let title: String
    let surface: Surface
    /// The Latin letter: matched by character on a Latin layout, by key position otherwise.
    let letter: Character
    /// The letter's ANSI key position (`kVK_ANSI_…`).
    let keyCode: UInt16

    var glyphs: String { "⌥" + String(letter).uppercased() }
    var tooltip: String { "\(title) (\(glyphs))" }

    /// Exactly ⌥ (Caps Lock aside) and this letter, on any layout.
    func matches(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard flags == .option, let base = event.charactersIgnoringModifiers?.lowercased(), !base.isEmpty else { return false }
        if base.unicodeScalars.allSatisfy(\.isASCII) { return base == String(letter) }
        return event.keyCode == keyCode
    }
}

enum SurfaceKeys {
    // Tab Overview and its actions bar (`mac-tab-selection` D4).
    static let selectAll = SurfaceKey(id: "overview.selectAll", title: "Select All", surface: .tabOverview, letter: "a", keyCode: 0)
    static let newSession = SurfaceKey(id: "overview.newSession", title: "New Session…", surface: .tabOverview,
                                       letter: "s", keyCode: 1)
    static let moveToSession = SurfaceKey(id: "overview.moveToSession", title: "Move to Session", surface: .tabOverview,
                                          letter: "m", keyCode: 46)
    static let splitView = SurfaceKey(id: "overview.splitView", title: "Split View", surface: .tabOverview,
                                      letter: "v", keyCode: 9)

    // ⌘P: its scopes, and the Now Playing row's Play or Pause.
    static let scopeAll = SurfaceKey(id: "palette.scopeAll", title: "All", surface: .palette, letter: "a", keyCode: 0)
    static let scopeSessions = SurfaceKey(id: "palette.scopeSessions", title: "Sessions", surface: .palette,
                                          letter: "s", keyCode: 1)
    static let scopeTabs = SurfaceKey(id: "palette.scopeTabs", title: "Tabs", surface: .palette, letter: "t", keyCode: 17)
    static let playPause = SurfaceKey(id: "palette.playPause", title: "Play or Pause", surface: .palette,
                                      letter: "p", keyCode: 35)

    // Tab Activity (mac-tab-activity D8).
    static let activitySleep = SurfaceKey(id: "activity.sleep", title: "Sleep", surface: .tabActivity, letter: "s", keyCode: 1)
    static let activitySelectAll = SurfaceKey(id: "activity.selectAll", title: "Select All", surface: .tabActivity,
                                              letter: "a", keyCode: 0)

    // The certificate warning (mac-certificate-remember). Return is Retry.
    static let showCertificate = SurfaceKey(id: "certificate.show", title: "Show Certificate", surface: .certificateWarning,
                                            letter: "c", keyCode: 8)
    static let visitAnyway = SurfaceKey(id: "certificate.visit", title: "Visit Anyway", surface: .certificateWarning,
                                        letter: "v", keyCode: 9)
    static let alwaysVisit = SurfaceKey(id: "certificate.always", title: "Always Visit", surface: .certificateWarning,
                                        letter: "a", keyCode: 0)

    static let all: [SurfaceKey] = [selectAll, newSession, moveToSession, splitView, scopeAll, scopeSessions, scopeTabs, playPause,
                                    activitySleep, activitySelectAll, showCertificate, visitAnyway, alwaysVisit]

    /// An input method is composing in `window`'s field: its keys are the composition's.
    @MainActor static func isComposing(in window: NSWindow?) -> Bool {
        (window?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    /// A key a panel's search field keeps while the panel closes on other shortcuts, by key
    /// position (any layout): ⌘A ⌘C ⌘V ⌘X ⌘Z ⇧⌘Z, arrows, Delete and Forward Delete with any
    /// modifier, and ⌃ line commands.
    static func isFieldEditingKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        let editingKeys: Set<UInt16> = [0, 6, 7, 8, 9]
        let movement: Set<UInt16> = [51, 117, 115, 119, 123, 124, 125, 126]
        return (editingKeys.contains(event.keyCode) && (flags == .command || (flags == [.command, .shift] && event.keyCode == 6)))
            || movement.contains(event.keyCode) || (flags.contains(.control) && !flags.contains(.command))
    }
}
