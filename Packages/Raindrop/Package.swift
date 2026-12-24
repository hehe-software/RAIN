// swift-tools-version: 6.0
// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import PackageDescription

let package = Package(
    name: "Raindrop",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "RaindropModels", targets: ["RaindropModels"]),
        .library(name: "RaindropImport", targets: ["RaindropImport"]),
        .library(name: "RaindropDarkMode", targets: ["RaindropDarkMode"]),
    ],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.20"),
    ],
    targets: [
        .target(
            name: "RaindropDarkMode",
            resources: [
                .copy("Resources/engine"),
                .copy("Resources/rain-dark.js"),
                .copy("Resources/dark-fixes.json"),
                .copy("Resources/DarkReader-LICENSE"),
                .copy("Resources/PROVENANCE.md"),
            ],
            linkerSettings: [.linkedFramework("Foundation"), .linkedFramework("WebKit")]
        ),
        .testTarget(name: "RaindropDarkModeTests", dependencies: ["RaindropDarkMode"]),
        .target(name: "RaindropModels"),
        .target(
            name: "RaindropImport",
            dependencies: [
                "RaindropModels",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),
        .testTarget(
            name: "RaindropModelsTests",
            dependencies: ["RaindropModels"]
        ),
        .testTarget(
            name: "RaindropImportTests",
            dependencies: [
                "RaindropImport",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ],
            exclude: ["Fixtures"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
