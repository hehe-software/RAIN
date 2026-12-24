// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// The emoji, icon and word tables (and the order they are tried in) are adapted from
// Search's `ImportArc.swift` `symbol(emoji:arcIcon:name:)`, remapped onto Rain's symbols:
// Search's licence follows.
//
// MIT License
//
// Copyright (c) 2026 Office Commun
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import Foundation
import RaindropModels

/// The session colours and symbols a destination offers, passed in by the app.
public struct ImportPalette: Sendable, Equatable {
    public struct Color: Sendable, Equatable {
        public let name: String
        public let red: Double
        public let green: Double
        public let blue: Double
        /// Gray: chosen for colourless sources, never cycled to.
        public let isNeutral: Bool

        public init(name: String, red: Double, green: Double, blue: Double, isNeutral: Bool = false) {
            self.name = name
            self.red = red
            self.green = green
            self.blue = blue
            self.isNeutral = isNeutral
        }
    }

    public let colors: [Color]
    public let symbols: [String]
    public let fallbackSymbol: String

    public init(colors: [Color], symbols: [String], fallbackSymbol: String) {
        self.colors = colors
        self.symbols = symbols
        self.fallbackSymbol = fallbackSymbol
    }
}

/// Maps a source's space colour, emoji, icon and name onto a palette.
enum ImportAppearance {
    /// The nearest palette colour by hue; low saturation becomes the neutral colour.
    static func color(_ color: ImportedColor, in palette: ImportPalette) -> String? {
        let (hue, saturation, brightness) = hsb(color.red, color.green, color.blue)
        if saturation < 0.18 || brightness < 0.12, let neutral = palette.colors.first(where: \.isNeutral) {
            return neutral.name
        }
        return palette.colors.filter { !$0.isNeutral }.min { first, second in
            hueDistance(hue, hsb(first.red, first.green, first.blue).0) < hueDistance(hue, hsb(second.red, second.green, second.blue).0)
        }?.name
    }

    /// A colour for the n-th session that came without one, cycling the hues.
    static func cycledColor(_ index: Int, in palette: ImportPalette) -> String? {
        let hues = palette.colors.filter { !$0.isNeutral }
        guard !hues.isEmpty else { return palette.colors.first?.name }
        return hues[index % hues.count].name
    }

    /// The source's icon, then its emoji, then a word in its name; the first candidate the
    /// palette offers wins, else the palette's fallback.
    static func symbol(emoji: String?, iconName: String?, name: String, in palette: ImportPalette) -> String {
        let offered = Set(palette.symbols)
        func pick(_ concept: Concept?) -> String? { concept?.candidates.first(where: offered.contains) }
        if let iconName, let symbol = pick(byIcon[iconName.lowercased()]) { return symbol }
        if let emoji {
            let bare = String(String.UnicodeScalarView(emoji.unicodeScalars.filter { $0.value != 0xFE0F }))
            if let concept = concepts.first(where: { $0.emoji.contains(bare) }), let symbol = pick(concept) { return symbol }
        }
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for concept in concepts where concept.words.contains(where: { key in words.contains { $0 == key || (key.count >= 4 && $0.hasPrefix(key)) } }) {
            if let symbol = pick(concept) { return symbol }
        }
        return palette.fallbackSymbol
    }

    // MARK: - Tables

    struct Concept {
        let candidates: [String]
        let emoji: Set<String>
        let words: [String]
    }

    static let concepts: [Concept] = [
        Concept(candidates: ["briefcase.fill", "briefcase"], emoji: ["💼", "👔", "📊", "📈", "🗂", "🏢", "🏛", "🏙"], words: ["work", "job", "office", "client", "company", "business"]),
        Concept(candidates: ["house.fill", "house"], emoji: ["🏠", "🏡", "🛋"], words: ["home", "personal", "perso", "family", "house"]),
        Concept(candidates: ["wrench.fill", "hammer.fill"], emoji: ["🧑‍💻", "👨‍💻", "👩‍💻", "⌨", "🛠", "🔧", "⚙", "🖥", "💻", "🧑‍🔧"], words: ["code", "dev", "github", "eng", "engineering", "tools"]),
        Concept(candidates: ["star.fill", "sparkles"], emoji: ["✨", "🤖", "🪄", "⭐", "🌟"], words: ["ai", "gpt", "claude", "llm", "favorites", "star"]),
        Concept(candidates: ["lightbulb.fill"], emoji: ["💡", "🧠"], words: ["idea", "ideas", "think", "brain"]),
        Concept(candidates: ["gamecontroller.fill"], emoji: ["🎮", "🕹", "👾"], words: ["game", "games", "gaming", "play"]),
        Concept(candidates: ["airplane"], emoji: ["✈", "🧳", "🌍", "🌎", "🌏", "🗺", "🏖", "🌴", "⛱", "🏝"], words: ["travel", "trip", "vacation", "holiday"]),
        Concept(candidates: ["music.note"], emoji: ["🎵", "🎶", "🎧", "🎸", "🎹"], words: ["music", "audio", "podcast"]),
        Concept(candidates: ["paintbrush.fill"], emoji: ["🎨", "🖌", "🖍", "✏", "📷", "📸"], words: ["design", "art", "creative", "figma", "photo"]),
        Concept(candidates: ["book.fill"], emoji: ["📚", "📖", "📕", "📘", "📰"], words: ["read", "reading", "news", "research", "books"]),
        Concept(candidates: ["graduationcap.fill"], emoji: ["🎓", "🏫", "✍"], words: ["school", "study", "course", "uni", "university", "learn"]),
        Concept(candidates: ["cart.fill"], emoji: ["🛒", "🛍", "💸", "💰", "💳"], words: ["shop", "shopping", "money", "finance", "buy"]),
        Concept(candidates: ["bolt.fill"], emoji: ["⚡", "🏋", "💪", "🏃", "⚽", "🏀"], words: ["sport", "gym", "fitness", "energy"]),
        Concept(candidates: ["leaf.fill"], emoji: ["🌿", "🌱", "🍃", "🦋", "🌸", "🌳"], words: ["garden", "nature", "plants"]),
        Concept(candidates: ["heart.fill"], emoji: ["❤", "💖", "💕", "🥰", "😍"], words: ["love", "health", "dating"]),
        Concept(candidates: ["flame.fill"], emoji: ["🔥"], words: ["hot", "fire", "trending"]),
        Concept(candidates: ["moon.fill"], emoji: ["🌙", "🌛", "🌜"], words: ["night", "evening", "sleep"]),
        Concept(candidates: ["sun.max.fill"], emoji: ["☀", "🌞", "🌤"], words: ["morning", "sun", "daily"]),
        Concept(candidates: ["cloud.fill"], emoji: ["☁", "⛅"], words: ["cloud", "infra", "server"]),
        Concept(candidates: ["person.fill"], emoji: ["👤", "🙂", "😀", "👥"], words: ["social", "people", "friends", "me"]),
        Concept(candidates: ["tray.fill"], emoji: ["📥", "📧", "✉"], words: ["mail", "inbox", "email"]),
        Concept(candidates: ["bookmark.fill"], emoji: ["🔖"], words: ["saved", "later", "bookmarks"]),
        Concept(candidates: ["folder.fill"], emoji: ["📁", "📂"], words: ["projects", "files", "docs"]),
    ]

    /// Arc's built-in space icons, by the name its sidebar file gives them.
    static let byIcon: [String: Concept] = {
        func concept(_ symbol: String) -> Concept? { concepts.first { $0.candidates.contains(symbol) } }
        let pairs: [(String, String)] = [
            ("construction", "wrench.fill"), ("people", "person.fill"), ("star", "star.fill"),
            ("bulb", "lightbulb.fill"), ("leaf", "leaf.fill"), ("heart", "heart.fill"), ("book", "book.fill"),
        ]
        var out: [String: Concept] = [:]
        for (icon, symbol) in pairs { out[icon] = concept(symbol) }
        return out
    }()

    // MARK: - Colour maths

    static func hsb(_ red: Double, _ green: Double, _ blue: Double) -> (Double, Double, Double) {
        let high = max(red, green, blue), low = min(red, green, blue), delta = high - low
        guard delta > 0 else { return (0, 0, high) }
        var hue: Double
        if high == red { hue = (green - blue) / delta } else if high == green { hue = 2 + (blue - red) / delta } else { hue = 4 + (red - green) / delta }
        hue *= 60
        if hue < 0 { hue += 360 }
        return (hue, high == 0 ? 0 : delta / high, high)
    }

    static func hueDistance(_ first: Double, _ second: Double) -> Double {
        let distance = abs(first - second).truncatingRemainder(dividingBy: 360)
        return min(distance, 360 - distance)
    }
}
