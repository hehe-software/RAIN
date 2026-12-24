// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation

nonisolated struct FilterListEntry: Codable, Identifiable, Sendable {
    enum Level: String, Codable, Sendable {
        case standard
        case aggressive
    }

    var id: String
    var title: String
    var url: URL
    var defaultEnabled: Bool
    var level: Level
    var locales: [String]?
    var updateHours: Int
    /// False means the list is fetched on first launch and is not shipped in the bundle.
    var bundle: Bool? = nil

    /// Fixed bundled catalog identities, never inferred from a URL or list text.
    /// Custom entries always have a custom- ID and receive no permissions.
    var scriptletPermissions: UInt8 {
        switch id {
        case "ubo-filters", "ubo-badware", "ubo-privacy", "ubo-quick-fixes",
             "ubo-unbreak", "ubo-annoyances", "brave-specific", "brave-ios-specific", "brave-unbreak",
             "brave-firstparty":
            return 1 << 0 // TRUSTED
        default:
            return 0
        }
    }

    var isRegional: Bool { !(locales ?? []).isEmpty }
    var isCustom: Bool { id.hasPrefix("custom-") }
}

nonisolated struct FilterListCatalog: Codable, Sendable {
    var version: Int
    var lists: [FilterListEntry]

    func enabledEntries(
        locale: Locale,
        level: FilterListEntry.Level,
        overrides: [String: Bool]
    ) -> [FilterListEntry] {
        lists.filter { entry in
            if let override = overrides[entry.id] {
                return override
            }
            if entry.level == .aggressive, level == .standard {
                return false
            }
            return isEnabled(entry, locale: locale, overrides: overrides)
        }
    }

    func isEnabled(_ entry: FilterListEntry, locale: Locale, overrides: [String: Bool]) -> Bool {
        if let override = overrides[entry.id] {
            return override
        }
        if let locales = entry.locales, !locales.isEmpty {
            return entry.defaultEnabled && Self.localeMatches(locale, locales: locales)
        }
        return entry.defaultEnabled
    }

    func includingCustomLists() -> FilterListCatalog {
        var copy = self
        copy.lists.removeAll { $0.id.hasPrefix("custom-") }
        let existing = Set(copy.lists.map(\.id))
        for entry in FilterListPreferences.customEntries() where !existing.contains(entry.id) {
            copy.lists.append(entry)
        }
        return copy
    }

    private static func localeMatches(_ locale: Locale, locales: [String]) -> Bool {
        let code = locale.language.languageCode?.identifier.lowercased() ?? ""
        let identifier = locale.identifier.lowercased()
        return locales.contains { raw in
            let loc = raw.lowercased()
            if loc.isEmpty { return false }
            return code == loc
                || identifier == loc
                || identifier.hasPrefix(loc + "_")
                || identifier.hasPrefix(loc + "-")
        }
    }
}

nonisolated enum FilterListPreferences {
    static let overridesKey = "browser_filter_overrides"
    private static let levelKey = "browser_filter_level"
    private static let customURLsKey = "browser_filter_custom_urls"

    static var overrides: [String: Bool] {
        get {
            guard let dict = TestHostIsolation.defaults.dictionary(forKey: overridesKey) else { return [:] }
            var result: [String: Bool] = [:]
            for (key, value) in dict {
                if let flag = value as? Bool {
                    result[key] = flag
                } else if let number = value as? NSNumber {
                    result[key] = number.boolValue
                }
            }
            return result
        }
        set {
            TestHostIsolation.defaults.set(newValue, forKey: overridesKey)
        }
    }

    static var level: FilterListEntry.Level {
        get {
            FilterListEntry.Level(rawValue: TestHostIsolation.defaults.string(forKey: levelKey) ?? "") ?? .standard
        }
        set {
            TestHostIsolation.defaults.set(newValue.rawValue, forKey: levelKey)
        }
    }

    static var customURLs: [URL] {
        get {
            (TestHostIsolation.defaults.stringArray(forKey: customURLsKey) ?? []).compactMap(URL.init(string:))
        }
        set {
            TestHostIsolation.defaults.set(newValue.map(\.absoluteString), forKey: customURLsKey)
        }
    }

    static func customID(for url: URL) -> String {
        customID(forURLString: url.absoluteString)
    }

    static func customID(forURLString string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "custom-\(hex.prefix(8))"
    }

    static func customEntries() -> [FilterListEntry] {
        customURLs.map { url in
            FilterListEntry(
                id: customID(for: url),
                title: customTitle(for: url),
                url: url,
                defaultEnabled: true,
                level: .standard,
                locales: nil,
                updateHours: 24
            )
        }
    }

    static func addCustomURL(_ url: URL) {
        var urls = customURLs
        if urls.contains(where: { $0.absoluteString == url.absoluteString }) { return }
        urls.append(url)
        customURLs = urls
    }

    static func removeCustom(id: String) {
        customURLs = customURLs.filter { customID(for: $0) != id }
        var next = overrides
        next[id] = nil
        overrides = next
        try? FileManager.default.removeItem(at: BrowserFilterStorage.listTextURL(id))
        try? FileManager.default.removeItem(at: BrowserFilterStorage.listMetaURL(id))
    }

    private static func customTitle(for url: URL) -> String {
        if let host = url.host(), !host.isEmpty {
            let path = url.path
            if path.isEmpty || path == "/" { return host }
            return host + path
        }
        return url.absoluteString
    }
}

nonisolated enum FilterListCatalogLoader {
    /// The catalog ships in the bundle. Each list refreshes from its own publisher URL.
    static func load() async -> FilterListCatalog {
        bundled()
    }

    static func bundled() -> FilterListCatalog {
        var catalog: FilterListCatalog
        if let url = BrowserFilterStorage.bundleResource(
            "filter-lists",
            extension: "json",
            subdirectories: ["Browser/Resources", "Resources", "Browser"]
        ), let decoded = decode(from: url) {
            catalog = decoded
        } else {
            catalog = FilterListCatalog(version: 1, lists: [])
        }
        #if DEBUG
        catalog.lists.append(contentsOf: debugLists())
        #endif
        return catalog
    }

    #if DEBUG
    private static func debugLists() -> [FilterListEntry] {
        [
            FilterListEntry(
                id: "mock-local",
                title: "Mock fixture list",
                url: URL(string: "http://localhost:8766/mock-list.txt")!,
                defaultEnabled: false,
                level: .standard,
                locales: nil,
                updateHours: 1
            ),
            FilterListEntry(
                id: "mock-aggressive",
                title: "Mock aggressive list",
                url: URL(string: "http://localhost:8766/mock-aggressive.txt")!,
                defaultEnabled: true,
                level: .aggressive,
                locales: nil,
                updateHours: 1
            ),
        ]
    }
    #endif

    private static func decode(from url: URL) -> FilterListCatalog? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    private static func decode(_ data: Data) -> FilterListCatalog? {
        try? JSONDecoder().decode(FilterListCatalog.self, from: data)
    }
}

nonisolated enum BrowserFilterStorage {
    /// Tests point list, engine, and resource files here. Production leaves it nil.
    static var rootOverride: URL? {
        get { StorageLayout.browserDirectoryOverride }
        set { StorageLayout.browserDirectoryOverride = newValue }
    }

    static var root: URL {
        let url = StorageLayout.browserDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var listsDirectory: URL {
        let url = root.appendingPathComponent("lists", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var engineURL: URL { root.appendingPathComponent("engine.dat") }
    static var engineAggressiveURL: URL { root.appendingPathComponent("engine-aggressive.dat") }
    static var compiledIndexURL: URL { root.appendingPathComponent("compiled.json") }

    static func listTextURL(_ id: String) -> URL {
        listsDirectory.appendingPathComponent("\(id).txt")
    }

    static func listMetaURL(_ id: String) -> URL {
        listsDirectory.appendingPathComponent("\(id).meta.json")
    }

    static func bundleResource(_ name: String, extension ext: String, subdirectories: [String]) -> URL? {
        let bundle = Bundle.main
        for subdirectory in subdirectories {
            if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: subdirectory) {
                return url
            }
        }
        if let url = bundle.url(forResource: name, withExtension: ext) {
            return url
        }
        return bundle.urls(forResourcesWithExtension: ext, subdirectory: nil)?
            .first { $0.deletingPathExtension().lastPathComponent == name }
    }

    static func firstRunJSONURLs() -> [URL] {
        let bundle = Bundle.main
        let subdirectories = ["Browser/Resources/first-run", "Resources/first-run", "first-run"]
        for subdirectory in subdirectories {
            if let urls = bundle.urls(forResourcesWithExtension: "json", subdirectory: subdirectory), !urls.isEmpty {
                return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
            }
        }
        let ids = FilterListCatalogLoader.bundled().lists.compactMap { entry -> String? in
            guard entry.defaultEnabled, entry.level == .standard, entry.bundle != false else { return nil }
            if let locales = entry.locales, !locales.isEmpty { return nil }
            return entry.id
        }
        return ids.compactMap { bundle.url(forResource: $0, withExtension: "json") }
    }

    static func bundledEngineURL() -> URL? {
        bundleResource(
            "engine",
            extension: "dat",
            subdirectories: ["Browser/Resources/first-run", "Resources/first-run", "first-run"]
        )
    }

    static func bundledResourcesJSON() -> String? {
        guard let url = bundleResource(
            "resources",
            extension: "json",
            subdirectories: ["Browser/Resources", "Resources", "Browser"]
        ) else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Keyed by the chunk's source text and `ruleShape`, never by the converted JSON. The converter
    /// writes unordered arrays (resource types) in a new order on every run, so a JSON key changed
    /// for unchanged lists and WebKit recompiled all of them whenever one list changed (3d.4).
    /// WebKit's own format is covered by its store: a lookup of an older format fails and the list
    /// is recompiled.
    static func contentRuleIdentifier(listID: String, chunk: Int, source: String) -> String {
        var hash = SHA256()
        hash.update(data: ruleShape)
        hash.update(data: Data([0]))
        hash.update(data: Data(source.utf8))
        let digest = hash.finalize()
        let prefix = String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
        return "rain.\(listID).\(chunk).\(prefix)"
    }

    /// Everything besides the source that shapes a chunk's JSON: the converter and Rain's code
    /// around it. `rain_adblock_version` is set by hand and has not moved with every FFI change,
    /// so the app's version and build stand in for the rest. Each update recompiles every list
    /// once, at its next compile. The source fingerprint does not include the build, so an update
    /// alone does not start a recompile.
    private static let ruleShape: Data = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? ""
        let build = info?["CFBundleVersion"] as? String ?? ""
        return Data("\(ContentBlockerConverter.engineVersion)\u{0}\(version)\u{0}\(build)".utf8)
    }()
}

nonisolated struct CompiledRuleIndex: Codable, Sendable {
    var identifiers: [String]
    var byList: [String: [String]]
    var fingerprint: String?
    var listStats: [String: ListStat]? = nil
    var compiledAt: Date? = nil

    /// When true, the next `save()` throws once and leaves the previous file untouched.
    static var failNextSave = false

    static func load() -> CompiledRuleIndex? {
        guard let data = try? Data(contentsOf: BrowserFilterStorage.compiledIndexURL) else { return nil }
        return try? JSONDecoder().decode(CompiledRuleIndex.self, from: data)
    }

    func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        if Self.failNextSave {
            Self.failNextSave = false
            throw CocoaError(.fileWriteUnknown)
        }
        let url = BrowserFilterStorage.compiledIndexURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    /// True when every required list has at least one identifier.
    func covers(_ listIDs: [String]) -> Bool {
        for id in listIDs {
            guard let ids = byList[id] else { return false }
            // Scriptlet-only lists can legitimately produce no WebKit rules.
            if ids.isEmpty && (listStats?[id]?.safariRules != 0 || id == "easylist" || id == "easyprivacy") {
                return false
            }
        }
        return true
    }

    func identifiers(matching level: FilterListEntry.Level, catalog: FilterListCatalog) -> [String] {
        let map = Dictionary(uniqueKeysWithValues: catalog.lists.map { ($0.id, $0.level) })
        if byList.isEmpty {
            return level == .standard ? identifiers : []
        }
        var result: [String] = []
        for (listID, ids) in byList {
            if (map[listID] ?? .standard) == level {
                result.append(contentsOf: ids)
            }
        }
        return result
    }
}
