// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit

/// The browsers Import From Browser knows: how to find them on this Mac and which of their
/// folders the user is asked to choose. The readers themselves live in Raindrop.
struct BrowserImportSource: Equatable, Sendable {
    /// Which Raindrop reader reads the folder.
    enum Kind: Equatable, Sendable {
        /// Arc's sidebar, profiles and history.
        case arc
        /// A Chromium browser's profiles, bookmarks and history (mac-browser-import design 8).
        case chromium
    }

    /// `ImportedBrowser.id`.
    let id: String
    var kind: Kind = .arc
    let name: String
    let bundleIDs: [String]
    /// The folder to choose, under `~/Library/Application Support`.
    let folder: String
    /// A file that must be in the chosen folder, so a wrong pick is caught before reading.
    let marker: String
    /// Listed even when it isn't installed: Arc's data outlives the app after 2026-12-22.
    let listedWhenMissing: Bool
}

enum BrowserImportSources {
    static let arc = BrowserImportSource(
        id: "arc",
        name: "Arc",
        bundleIDs: ["company.thebrowser.Browser"],
        folder: "Arc",
        marker: "StorableSidebar.json",
        listedWhenMissing: true
    )

    /// A Chromium browser: a root with `Local State` and profile folders, under
    /// `~/Library/Application Support/<folder>`. Listed only when installed.
    private static func chromium(_ id: String, _ name: String, _ bundleIDs: [String], folder: String) -> BrowserImportSource {
        BrowserImportSource(id: id, kind: .chromium, name: name, bundleIDs: bundleIDs, folder: folder, marker: "Local State", listedWhenMissing: false)
    }

    static let chromiumBrowsers: [BrowserImportSource] = [
        chromium("chrome", "Google Chrome", ["com.google.Chrome"], folder: "Google/Chrome"),
        chromium("chrome-beta", "Chrome Beta", ["com.google.Chrome.beta"], folder: "Google/Chrome Beta"),
        chromium("chrome-dev", "Chrome Dev", ["com.google.Chrome.dev"], folder: "Google/Chrome Dev"),
        chromium("chrome-canary", "Chrome Canary", ["com.google.Chrome.canary"], folder: "Google/Chrome Canary"),
        chromium("brave", "Brave", ["com.brave.Browser"], folder: "BraveSoftware/Brave-Browser"),
        chromium("vivaldi", "Vivaldi", ["com.vivaldi.Vivaldi"], folder: "Vivaldi"),
        chromium("edge", "Microsoft Edge", ["com.microsoft.edgemac"], folder: "Microsoft Edge"),
        chromium("comet", "Comet", ["ai.perplexity.comet"], folder: "Comet"),
        chromium("chromium", "Chromium", ["org.chromium.Chromium"], folder: "Chromium"),
        chromium("helium", "Helium", ["net.imput.helium"], folder: "net.imput.helium"),
    ]

    /// Any Chromium-style folder, for a browser that's gone (its data outlives the app) or
    /// one Rain doesn't know: named after the folder the person picks.
    static let otherChromium = BrowserImportSource(id: "chromium-folder", kind: .chromium, name: "Another Chromium browser",
                                                   bundleIDs: [], folder: "", marker: "Local State", listedWhenMissing: true)

    /// What an import from `folder` is called and recorded as: the source itself, or, for
    /// another Chromium browser, the folder's name ("folder:vivaldi").
    static func browser(for source: BrowserImportSource, folder: URL) -> (id: String, name: String) {
        guard source.id == otherChromium.id else { return (source.id, source.name) }
        let name = folder.lastPathComponent
        return ("folder:" + name.lowercased(), name)
    }

    /// In the sheet's order. Later slices add Firefox and Zen here.
    static let all: [BrowserImportSource] = [arc] + chromiumBrowsers + [otherChromium]

    static func source(forID id: String) -> BrowserImportSource? {
        all.first { $0.id == id }
    }

    static func name(forID id: String) -> String {
        if id.hasPrefix("folder:") { return String(id.dropFirst("folder:".count)) }
        return source(forID: id)?.name ?? id
    }

    /// Installed, or listed anyway.
    @MainActor
    static func available(workspace: NSWorkspace = .shared) -> [BrowserImportSource] {
        all.filter { source in
            source.listedWhenMissing || source.bundleIDs.contains { workspace.urlForApplication(withBundleIdentifier: $0) != nil }
        }
    }

    /// `~/Library/Application Support/<folder>` in the user's real home, not the sandbox
    /// container: the open panel starts there when the system allows it.
    static func expectedFolder(for source: BrowserImportSource) -> URL {
        realHome()
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(source.folder, isDirectory: true)
    }

    static func realHome() -> URL {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }
}
