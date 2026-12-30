// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

/// Settings ▸ Appearance ▸ App icon: every icon as a picture, in the look Rain has now.
struct AppIconPicker: View {
    let settings: AppIconSettings
    let canInteract: () -> Bool
    @Environment(\.colorScheme) private var scheme
    @State private var images: [String: CGImage] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsLabel(.appIcon, help: "Shown while Rain is open. When Rain is closed, the Dock shows \(AppIconChoice.standard.name).")
                .settingsAnchor(.appIcon)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 82), spacing: 6)], spacing: 10) {
                ForEach(AppIconChoice.all) { icon in
                    AppIconTile(icon: icon, image: images[icon.id], isSelected: settings.choice == icon) {
                        if canInteract() { settings.select(icon) }
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("appIconPicker")
        .task(id: scheme) {
            let dark = scheme == .dark
            images = await Task.detached(priority: .userInitiated) {
                AppIconChoice.all.reduce(into: [:]) { $0[$1.id] = $1.image(dark: dark, pixels: 192) }
            }.value
        }
    }
}

private struct AppIconTile: View {
    let icon: AppIconChoice
    let image: CGImage?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Group {
                    if let image { Image(decorative: image, scale: 2).resizable().interpolation(.high) } else { Color.clear }
                }
                .frame(width: 76, height: 76)
                .background {
                    // 62 pt is the icon's own shape inside its margins; the ring sits just outside it.
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 3)
                        .frame(width: 72, height: 72)
                        .opacity(isSelected ? 1 : 0)
                }
                Text(icon.name)
                    .font(.caption)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(icon.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("appIcon-\(icon.id)")
    }
}
