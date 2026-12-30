// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import ImageIO

/// One of the icons Rain can wear (`mac-app-icons`). `id` names its two files in the
/// `AppIcons` resource folder: `<id>-light.heic` and `<id>-dark.heic`.
struct AppIconChoice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String

    /// The bundle's own icon, which macOS draws itself.
    static let standard = AppIconChoice(id: "daybreak", name: "Daybreak")

    static let all: [AppIconChoice] = [
        standard,
        .init(id: "comic", name: "Comic"), .init(id: "swirl", name: "Swirl"),
        .init(id: "pastel", name: "Pastel"), .init(id: "sun-shower", name: "Sun Shower"),
        .init(id: "cat", name: "Cat"), .init(id: "ghost", name: "Ghost"),
        .init(id: "sheep", name: "Sheep"), .init(id: "pixels", name: "Pixels"),
        .init(id: "popsicle", name: "Popsicle"), .init(id: "disco", name: "Disco"),
        .init(id: "rug", name: "Rug"), .init(id: "cloud-curl", name: "Cloud Curl"),
        .init(id: "skylight", name: "Skylight"), .init(id: "paper-drops", name: "Paper Drops"),
        .init(id: "ink", name: "Ink"), .init(id: "linocut", name: "Linocut"),
        .init(id: "engraving", name: "Engraving"), .init(id: "gouache", name: "Gouache"),
        .init(id: "pixel-dusk", name: "Pixel Dusk"), .init(id: "gold-leaf", name: "Gold Leaf"),
        .init(id: "mosaic", name: "Mosaic"), .init(id: "embroidery", name: "Embroidery"),
        .init(id: "storm", name: "Storm"), .init(id: "golden-rain", name: "Golden Rain"),
    ]

    /// The icon at `pixels` across, with macOS's margins around the shape.
    func image(dark: Bool, pixels: Int) -> CGImage? {
        guard let url = Bundle.main.url(forResource: "\(id)-\(dark ? "dark" : "light")", withExtension: "heic",
                                        subdirectory: "AppIcons"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }
}

/// The icon Rain shows in the Dock and the app switcher while it is open. macOS offers no
/// public way to change a closed Mac app's icon, so a closed Rain shows the bundle's.
@MainActor
@Observable
final class AppIconSettings {
    static let shared = AppIconSettings()
    static let key = "browser_app_icon"

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    /// What the Dock shows now, so an appearance change that changes nothing sets nothing.
    @ObservationIgnored private var shown: String?

    private(set) var choice: AppIconChoice

    init(defaults: UserDefaults = TestHostIsolation.defaults) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.key)
        choice = AppIconChoice.all.first { $0.id == stored } ?? .standard
    }

    func select(_ next: AppIconChoice) {
        guard next != choice else { return }
        choice = next
        if next == .standard { defaults.removeObject(forKey: Self.key) } else { defaults.set(next.id, forKey: Self.key) }
        apply()
    }

    /// Once at launch, after the stored appearance is in place. The icon then follows Rain's
    /// light or dark look.
    func start() {
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.apply() }
        }
        apply()
    }

    private func apply() {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let next = choice == .standard ? nil : "\(choice.id)-\(dark)"
        guard next != shown else { return }
        if choice == .standard {
            NSApp.applicationIconImage = nil
        } else {
            // A missing picture leaves the icon that is there.
            guard let image = choice.image(dark: dark, pixels: 512) else { return }
            NSApp.applicationIconImage = NSImage(cgImage: image, size: NSSize(width: 512, height: 512))
        }
        shown = next
    }
}
