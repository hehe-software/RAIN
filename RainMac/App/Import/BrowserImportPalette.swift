// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropImport

/// Rain's session colours and symbols, as the import planner takes them.
enum BrowserImportPalette {
    static let rain = ImportPalette(
        colors: [
            .init(name: "blue", red: 0.0, green: 0.48, blue: 1.0),
            .init(name: "purple", red: 0.69, green: 0.32, blue: 0.87),
            .init(name: "pink", red: 0.94, green: 0.48, blue: 0.69),
            .init(name: "red", red: 1.0, green: 0.23, blue: 0.19),
            .init(name: "orange", red: 1.0, green: 0.58, blue: 0.0),
            .init(name: "yellow", red: 1.0, green: 0.8, blue: 0.0),
            .init(name: "green", red: 0.2, green: 0.78, blue: 0.35),
            .init(name: "gray", red: 0.56, green: 0.56, blue: 0.58, isNeutral: true),
        ],
        symbols: SpacePalette.symbols.map(\.name),
        fallbackSymbol: SpacePalette.defaultSymbol
    )

    /// Session names Rain gives a space without one: "Session 1", "Session 2"…
    static let untitledName = "Session"

    /// Tabs left free after an import, for the user's own browsing.
    static let reserve = 32
}
