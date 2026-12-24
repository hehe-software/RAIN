// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// A site shortcut's keycap (`mac-site-shortcuts` D6): "⌥A" or "Record Shortcut". A click,
/// Space or Return starts recording; then it owns every key in its window, so ⌘W doesn't
/// close Settings and ⌘Q doesn't quit. Escape cancels, Delete clears, Tab moves on, and any
/// other combination goes to `onRecord`, which keeps it (recording ends) or refuses it (the
/// row shows why and recording goes on).
final class ShortcutRecorderButton: NSButton {
    var chord: KeyChord? { didSet { refresh() } }
    var siteTitle = "" { didSet { refresh() } }
    /// True when the combination is kept.
    var onRecord: ((KeyChord) -> Bool)?
    var onClear: (() -> Void)?
    /// Recording ended without a kept combination (Escape, Tab, a click elsewhere).
    var onCancel: (() -> Void)?
    private(set) var isRecording = false
    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        bezelStyle = .push
        controlSize = .regular
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(toggleRecording(_:))
        setAccessibilityIdentifier("siteShortcut.recorder")
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func toggleRecording(_ sender: Any?) {
        isRecording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard !isRecording, let window else { return }
        isRecording = true
        window.makeFirstResponder(self)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording, event.window === self.window else { return event }
            return self.handle(event) ? nil : event
        }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            let inside = event.window === self.window && self.bounds.contains(self.convert(event.locationInWindow, from: nil))
            if !inside { self.stopRecording() }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
        refresh()
        announce("Type a shortcut")
    }

    func stopRecording(kept: Bool = false) {
        guard isRecording else { return }
        isRecording = false
        [keyMonitor, mouseMonitor].compactMap { $0 }.forEach(NSEvent.removeMonitor)
        keyMonitor = nil
        mouseMonitor = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        refresh()
        if !kept { onCancel?() }
    }

    /// One key while recording; true when it was used up here.
    func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        switch event.keyCode {
        case 53: // Escape
            stopRecording()
            return true
        case 51 where flags.isEmpty, 117 where flags.isEmpty: // Delete, Forward Delete
            stopRecording(kept: true)
            onClear?()
            return true
        case 48: // Tab: recording ends and the key moves the focus on.
            stopRecording()
            return false
        default:
            guard let chord = KeyChord(event: event) else {
                NSSound.beep()
                return true
            }
            if onRecord?(chord) == true {
                stopRecording(kept: true)
                announce(chord.spokenName)
            }
            return true
        }
    }

    override func keyDown(with event: NSEvent) {
        // Space and Return start recording, as a click does.
        if !isRecording, [49, 36, 76].contains(event.keyCode),
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            startRecording()
            return
        }
        super.keyDown(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopRecording() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func refresh() {
        // Recording shows in the title and the system focus ring the button has while it
        // records (it is the first responder).
        title = isRecording ? "Type Shortcut" : chord?.glyphs ?? "Record Shortcut"
        let site = siteTitle.isEmpty ? "this site" : siteTitle
        setAccessibilityLabel(chord == nil && !isRecording ? "Record shortcut for \(site)" : "Shortcut for \(site)")
        setAccessibilityValue(isRecording ? "Recording. Escape cancels, Delete removes." : chord?.spokenName ?? "")
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

/// The recorder in a SwiftUI row.
struct ShortcutRecorder: NSViewRepresentable {
    var chord: KeyChord?
    var siteTitle: String
    var onRecord: (KeyChord) -> Bool
    var onClear: () -> Void
    var onCancel: () -> Void

    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton(frame: .zero)
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.chord = chord
        button.siteTitle = siteTitle
        button.onRecord = onRecord
        button.onClear = onClear
        button.onCancel = onCancel
    }
}
