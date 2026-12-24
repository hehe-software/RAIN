// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

/// One Settings page (`mac-settings-redesign` D2): a grouped form that starts with the page's grey
/// line (and the Shortcuts filter above it), and scrolls to the row a search result opened (D4).
struct SettingsPane<Accessory: View, Content: View>: View {
    let page: SettingsPage
    /// The first group's title, when that group has one. A header right after the page's
    /// header section draws small and grey in a grouped form, so it joins the page's header.
    var heading: String?
    let accessory: Accessory
    let content: Content
    @Environment(SettingsNavigation.self) private var navigation: SettingsNavigation?

    init(_ page: SettingsPage, heading: String? = nil, @ViewBuilder accessory: () -> Accessory,
         @ViewBuilder content: () -> Content) {
        self.page = page
        self.heading = heading
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    EmptyView()
                } header: {
                    SettingsPageHeader(page: page, heading: heading, accessory: accessory)
                }
                content
            }
            .formStyle(.grouped)
            .onAppear { scrollToTarget(proxy) }
            .onChange(of: navigation?.target?.serial) { scrollToTarget(proxy) }
        }
    }

    /// After this layout pass, so a page that just appeared has its rows. A page whose rows are
    /// still arriving (the Shortcuts list as its filter clears) keeps trying for about 1.5 s,
    /// until the row shows or another result opens; if the form's own scrolling misses
    /// (unproven on macOS 15), the row's anchor view scrolls itself in.
    private func scrollToTarget(_ proxy: ScrollViewProxy) {
        guard let navigation, let target = navigation.target else { return }
        Self.scroll(to: target.id, serial: target.serial, proxy: proxy, navigation: navigation, tries: 30)
    }

    private static func scroll(to id: String, serial: Int, proxy: ScrollViewProxy,
                               navigation: SettingsNavigation, tries: Int) {
        DispatchQueue.main.async {
            guard navigation.target?.serial == serial else { return }
            proxy.scrollTo(id, anchor: .center)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard navigation.target?.serial == serial, !navigation.isAnchorVisible(id) else { return }
                if let view = navigation.anchorView(id) {
                    view.scrollToVisible(view.bounds)
                } else if tries > 1 {
                    scroll(to: id, serial: serial, proxy: proxy, navigation: navigation, tries: tries - 1)
                }
            }
        }
    }
}

extension SettingsPane where Accessory == EmptyView {
    init(_ page: SettingsPage, @ViewBuilder content: () -> Content) {
        self.init(page, accessory: { EmptyView() }, content: content)
    }
}

private struct SettingsPageHeader<Accessory: View>: View {
    let page: SettingsPage
    let heading: String?
    let accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            accessory
            Text(page.explanation)
                .font(.callout)
                .fontWeight(.regular)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let heading {
                Text(heading)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .padding(.top, 16)
                    // The form adds a section gap after this header; this takes it back to the
                    // space every other heading has above its group.
                    .padding(.bottom, -10)
                    .accessibilityAddTraits(.isHeader)
            }
        }
        .textCase(nil)
        .accessibilityElement(children: .contain)
    }
}

/// A row label with its help text as a secondary subtitle, the way System Settings shows a
/// description. Every help line is 12 pt callout, one size.
struct SettingsLabel: View {
    let title: String
    var help: String?

    init(title: String, help: String? = nil) {
        self.title = title
        self.help = help
    }

    /// The row's label is its search entry's title (D4).
    init(_ entry: SettingsEntry, help: String? = nil) {
        self.init(title: entry.title, help: help)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let help {
                Text(help)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension View {
    /// The row's scroll anchor, and the wash it takes for a moment when a search result opens it
    /// (D4, `mac-settings-redesign` D9). It wraps the row, so a picker's own `.id(revision)` inside
    /// doesn't replace the anchor.
    func settingsAnchor(_ entry: SettingsEntry) -> some View {
        modifier(SettingsAnchor(id: entry.id))
    }

    func settingsAnchor(id: String) -> some View {
        modifier(SettingsAnchor(id: id))
    }
}

private struct SettingsAnchor: ViewModifier {
    let id: String
    @Environment(SettingsNavigation.self) private var navigation: SettingsNavigation?
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let lit = navigation?.highlighted == id
        content
            .background {
                RoundedRectangle(cornerRadius: ChromeTokens.Control.radius, style: .continuous)
                    .fill(Color(nsColor: ChromeTokens.Control.wash(.pressed, dark: scheme == .dark)))
                    .padding(.horizontal, -5)
                    .padding(.vertical, -5)
                    .opacity(lit ? 1 : 0)
                    .animation(Motion.reduceMotion ? nil : .easeOut(duration: 0.45), value: lit)
                    .accessibilityHidden(true)
            }
            .background { SettingsAnchorProbe(id: id, navigation: navigation) }
            .id(id)
    }
}

/// A view the size of the row, registered with the navigation by the row's id.
private struct SettingsAnchorProbe: NSViewRepresentable {
    let id: String
    let navigation: SettingsNavigation?

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.anchor = (id, navigation)
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.anchor = (id, navigation)
    }

    /// Registers while it is in a window and steps aside when it leaves, so a row from a page
    /// that is going away never stands in for the same row on the page shown.
    final class ProbeView: NSView {
        var anchor: (id: String, navigation: SettingsNavigation?)? {
            didSet {
                if let old = oldValue, old.id != anchor?.id { old.navigation?.unregister(anchor: self, id: old.id) }
                if window != nil { register() }
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { register() } else if let anchor { anchor.navigation?.unregister(anchor: self, id: anchor.id) }
        }

        private func register() {
            guard let anchor else { return }
            anchor.navigation?.register(anchor: self, id: anchor.id)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

/// A stock search field for a page (the Shortcuts filter), a size up like the panel's.
struct SettingsFilterField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    var identifier: String?

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.controlSize = .large
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        if let identifier { field.setAccessibilityIdentifier(identifier) }
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        // The action also hears the clear button, which sends no text change.
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        @objc func changed(_ sender: NSSearchField) {
            if text.wrappedValue != sender.stringValue { text.wrappedValue = sender.stringValue }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            changed(field)
        }
    }
}
