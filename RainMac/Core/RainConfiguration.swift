// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Shared remote config at `https://www.hehe.software/rain/config.json`.
/// `resources` gates the scriptlet feed. `playlist` and `builds` gate Playlist.
/// A build override applies only when its key is this app's version or
/// `version (build)`. Another product's build key is left unused.
enum RainConfiguration {
    static let remoteURL = URL(string: "https://www.hehe.software/rain/config.json")!
    /// The page Rain for iPhone and iPad links to; it covers Rain for Mac in both channels.
    static let privacyPolicyURL = URL(string: "https://hehe.software/rain/privacy-policy.html")!

    /// `Application Support/RainMac/config.json`, beside the browser filter directory.
    static var fileURL: URL {
        StorageLayout.configurationFileURL
    }

    static func storedDocument() -> RainConfigDocument? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(RainConfigDocument.self, from: data)
    }

    /// Absent `resources` or an absent `enabled` flag means the library feed is on.
    static var resourcesEnabled: Bool {
        storedDocument()?.resources?.enabled ?? true
    }

    /// Resolved Playlist flags for this app's version and build.
    /// A missing document or a missing `playlist` object uses the shipping defaults.
    static func playlistFlags() -> PlaylistSettings {
        playlistFlags(
            in: storedDocument(),
            version: RainBuildIdentity.version,
            build: RainBuildIdentity.build
        )
    }

    /// Base `playlist`, then `builds[version]`, then `builds["version (build)"]`.
    /// Only keys present in an override replace the value so far. `clearCache`
    /// forces `cacheFirst` off after that merge.
    static func playlistFlags(
        in document: RainConfigDocument?,
        version: String,
        build: String
    ) -> PlaylistSettings {
        var flags = document?.playlist ?? .shipping
        if let builds = document?.builds {
            if let versionOverride = builds[version] {
                flags.apply(versionOverride)
            }
            if let buildOverride = builds["\(version) (\(build))"] {
                flags.apply(buildOverride)
            }
        }
        if flags.clearCache, flags.cacheFirst {
            flags.cacheFirst = false
        }
        return flags
    }

    /// Dedicated session. The resource timeout bounds the whole transfer, so a drip of bytes cannot hold the refresh open for days.
    private static let session: URLSession = {
        let configuration = RainNetwork.ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 60
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = ["Accept": "application/json", "User-Agent": "RainBrowser/1.0"]
        return URLSession(configuration: configuration)
    }()

    /// A nil URL, a non-success status, a decode failure, or a thrown removal
    /// leaves the last accepted document on disk.
    static func refresh(session: URLSession? = nil) async {
        let active = session ?? self.session
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await active.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode
            guard let document = accepted(status: status, body: data) else { return }
            try await accept(document)
        } catch {
            FilterLog.log("rain-config", "refresh kept the last document")
        }
    }

    /// Persists `document`. Disabling writes the document, corrects the published
    /// engines, then deletes the record. A failed delete leaves that disabled
    /// document in place. Accepting a document invalidates feed responses already in flight.
    static func accept(_ document: RainConfigDocument) async throws {
        AdblockResources.prepareStorage()
        if document.resources?.enabled == false {
            try ResourceLibraryPublication.bump {
                try write(document)
            }
            await refreshPlaylistFlags()
            await EngineStore.shared.applyCurrentResources()
            try AdblockResources.removeStoredLibrary()
            return
        }
        try ResourceLibraryPublication.bump {
            try write(document)
        }
        await refreshPlaylistFlags()
    }

    private static func refreshPlaylistFlags() async {
        await MainActor.run {
            PlaylistCenter.model?.refreshFlags()
        }
    }

    private static func accepted(status: Int?, body: Data) -> RainConfigDocument? {
        guard let status, (200..<300).contains(status) else { return nil }
        return try? JSONDecoder().decode(RainConfigDocument.self, from: body)
    }

    private static func write(_ document: RainConfigDocument) throws {
        let url = fileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(document)
        try data.write(to: url, options: .atomic)
    }
}

/// Rain config document. Unknown keys are ignored. A value of the wrong type
/// fails decoding, and the caller treats that like a failed fetch.
nonisolated struct RainConfigDocument: Codable, Equatable, Sendable {
    var resources: ResourcesConfig?
    var playlist: PlaylistSettings?
    var builds: [String: PlaylistBuildOverride]?

    struct ResourcesConfig: Codable, Equatable, Sendable {
        var enabled: Bool?
    }

    init(
        resources: ResourcesConfig? = nil,
        playlist: PlaylistSettings? = nil,
        builds: [String: PlaylistBuildOverride]? = nil
    ) {
        self.resources = resources
        self.playlist = playlist
        self.builds = builds
    }
}

/// Playlist section of the shared config. Missing keys use the shipping defaults.
nonisolated struct PlaylistSettings: Codable, Equatable, Sendable {
    var enabled: Bool
    var cacheFirst: Bool
    var resolvePageOnly: Bool
    var clearCache: Bool

    static let shipping = PlaylistSettings(
        enabled: true,
        cacheFirst: false,
        resolvePageOnly: false,
        clearCache: false
    )

    init(enabled: Bool, cacheFirst: Bool, resolvePageOnly: Bool, clearCache: Bool) {
        self.enabled = enabled
        self.cacheFirst = cacheFirst
        self.resolvePageOnly = resolvePageOnly
        self.clearCache = clearCache
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, cacheFirst, resolvePageOnly, clearCache
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? Self.shipping.enabled
        cacheFirst = try values.decodeIfPresent(Bool.self, forKey: .cacheFirst) ?? Self.shipping.cacheFirst
        resolvePageOnly = try values.decodeIfPresent(Bool.self, forKey: .resolvePageOnly) ?? Self.shipping.resolvePageOnly
        clearCache = try values.decodeIfPresent(Bool.self, forKey: .clearCache) ?? Self.shipping.clearCache
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(enabled, forKey: .enabled)
        try container.encode(cacheFirst, forKey: .cacheFirst)
        try container.encode(resolvePageOnly, forKey: .resolvePageOnly)
        try container.encode(clearCache, forKey: .clearCache)
    }

    mutating func apply(_ override: PlaylistBuildOverride) {
        if let enabled = override.enabled { self.enabled = enabled }
        if let cacheFirst = override.cacheFirst { self.cacheFirst = cacheFirst }
        if let resolvePageOnly = override.resolvePageOnly { self.resolvePageOnly = resolvePageOnly }
        if let clearCache = override.clearCache { self.clearCache = clearCache }
    }
}

/// One `builds` entry. Absent keys leave the value already resolved.
nonisolated struct PlaylistBuildOverride: Codable, Equatable, Sendable {
    var enabled: Bool?
    var cacheFirst: Bool?
    var resolvePageOnly: Bool?
    var clearCache: Bool?

    init(
        enabled: Bool? = nil,
        cacheFirst: Bool? = nil,
        resolvePageOnly: Bool? = nil,
        clearCache: Bool? = nil
    ) {
        self.enabled = enabled
        self.cacheFirst = cacheFirst
        self.resolvePageOnly = resolvePageOnly
        self.clearCache = clearCache
    }
}

enum RainBuildIdentity {
    #if RAIN_DIRECT
    static let channel: String = "direct"
    #else
    static let channel: String = "appstore"
    #endif

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }
}
