// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Reader appearance. Raw values and storage key match iOS `BrowserReader` at 5ff28c5.
nonisolated enum ReaderTheme: String, Codable, CaseIterable, Sendable {
    case automatic, white, sepia, gray, black

    var title: String {
        switch self {
        case .black: "Night"
        default: rawValue.capitalized
        }
    }

    func colors(dark: Bool) -> (background: String, text: String) {
        switch self {
        case .automatic: dark ? ("#111111", "#eeeeee") : ("#ffffff", "#222222")
        case .white: ("#ffffff", "#222222")
        case .sepia: ("#f4ecd8", "#4e4435")
        case .gray: ("#3a3a3c", "#eeeeee")
        case .black: ("#111111", "#eeeeee")
        }
    }
}

nonisolated enum ReaderFont: String, Codable, CaseIterable, Sendable {
    case newYork, athelas, charter, georgia, palatino, sanFrancisco

    var title: String {
        switch self {
        case .newYork: "New York"
        case .sanFrancisco: "San Francisco"
        default: rawValue.capitalized
        }
    }

    var css: String {
        switch self {
        case .newYork: "ui-serif, Georgia, serif"
        case .sanFrancisco: "-apple-system, sans-serif"
        default: "\(title), Georgia, serif"
        }
    }
}

nonisolated struct BrowserReaderSettings: Codable, Equatable, Sendable {
    var font: ReaderFont
    var theme: ReaderTheme
    var scale: Double

    init(font: ReaderFont = .sanFrancisco, theme: ReaderTheme = .automatic, scale: Double = 1.0) {
        self.font = font
        self.theme = theme
        self.scale = scale
    }

    static let minimumScale = 0.75
    static let maximumScale = 2.0
    static let scaleStep = 0.1

    func clamped() -> Self {
        var copy = self
        copy.scale = min(max(scale, Self.minimumScale), Self.maximumScale)
        return copy
    }

    static func key(_ profileID: UUID) -> String {
        "browser_reader_\(profileID.uuidString)"
    }

    static func load(profileID: UUID, defaults: UserDefaults = TestHostIsolation.defaults) -> Self {
        guard let data = defaults.data(forKey: key(profileID)),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value.clamped()
    }

    func save(profileID: UUID, defaults: UserDefaults = TestHostIsolation.defaults) {
        let stored = clamped()
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Self.key(profileID))
        }
    }
}
