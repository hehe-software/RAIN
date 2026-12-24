// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

public struct WebsiteDarkTheme: Codable, Sendable {
    public let id: String
    public let name: String
    public let bg: String
    public let text: String
    public let imageBrightness: Double
    public var grayscale: Double = 0
    public var sepia: Double = 0
    public var bold = false
    public var mode = "dark"

    public init(id: String, name: String, bg: String, text: String, imageBrightness: Double,
                grayscale: Double = 0, sepia: Double = 0, bold: Bool = false, mode: String = "dark") {
        self.id = id; self.name = name; self.bg = bg; self.text = text
        self.imageBrightness = imageBrightness; self.grayscale = grayscale
        self.sepia = sepia; self.bold = bold; self.mode = mode
    }

    public static let all: [Self] = [
        Self(id: "dark", name: "Dark", bg: "#1B1C1E", text: "#DCDCDC", imageBrightness: 0.9),
        Self(id: "black", name: "Black", bg: "#000000", text: "#E6E6E6", imageBrightness: 1),
        Self(id: "gray", name: "Gray", bg: "#2B2B2E", text: "#D0D0D0", imageBrightness: 0.95),
        Self(id: "sepia", name: "Sepia", bg: "#27231B", text: "#D8C7A3", imageBrightness: 0.9, sepia: 0.4),
        Self(id: "paper", name: "Paper", bg: "#191D25", text: "#C8CCD4", imageBrightness: 0.95),
        Self(id: "focus", name: "Focus", bg: "#14160F", text: "#C6C8BC", imageBrightness: 0.9)
    ]
    public static func resolve(_ id: String) -> Self { all.first { $0.id == id } ?? all[0] }
    public var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self))) as? [String: Any] ?? [:]
    }
}
