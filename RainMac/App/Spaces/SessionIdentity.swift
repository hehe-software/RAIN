// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// How a session's tabs identify themselves to websites (mac-session-identity). Only the
/// User-Agent header and `navigator.userAgent` change; `.rain` is no override at all.
enum SessionIdentity: Equatable, Sendable {
    case rain
    case preset(Preset)
    case custom(String)

    enum Preset: String, CaseIterable, Sendable {
        case safariIPhone, safariIPad, chromeMac, chromeWindows, edgeWindows, firefoxLinux

        var title: String {
            switch self {
            case .safariIPhone: "Safari on iPhone"
            case .safariIPad: "Safari on iPad"
            case .chromeMac: "Chrome on Mac"
            case .chromeWindows: "Chrome on Windows"
            case .edgeWindows: "Edge on Windows"
            case .firefoxLinux: "Firefox on Linux"
            }
        }

        /// Versions stay current on their own: Chrome, Edge and Firefox ship every four
        /// weeks (counted from a known release), Apple's mobile Safari follows this Mac's OS
        /// number (iOS and macOS share it since 26).
        var userAgent: String {
            let chrome = Self.releases(since: (2024, 11, 12), first: 131)
            let firefox = Self.releases(since: (2024, 11, 26), first: 133)
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let apple = os.majorVersion >= 26 ? os.majorVersion : 26
            switch self {
            case .safariIPhone:
                return "Mozilla/5.0 (iPhone; CPU iPhone OS \(apple)_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(apple).0 Mobile/15E148 Safari/604.1"
            case .safariIPad:
                return "Mozilla/5.0 (iPad; CPU OS \(apple)_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(apple).0 Mobile/15E148 Safari/604.1"
            case .chromeMac:
                return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome).0.0.0 Safari/537.36"
            case .chromeWindows:
                return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome).0.0.0 Safari/537.36"
            case .edgeWindows:
                return "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/\(chrome).0.0.0 Safari/537.36 Edg/\(chrome).0.0.0"
            case .firefoxLinux:
                return "Mozilla/5.0 (X11; Linux x86_64; rv:\(firefox).0) Gecko/20100101 Firefox/\(firefox).0"
            }
        }

        /// The release in effect today for a four-week cadence that shipped `first` on `date`.
        private static func releases(since date: (Int, Int, Int), first: Int) -> Int {
            let start = DateComponents(calendar: Calendar(identifier: .gregorian), year: date.0, month: date.1, day: date.2).date ?? .distantPast
            let days = Calendar(identifier: .gregorian).dateComponents([.day], from: start, to: Date()).day ?? 0
            return first + max(0, days / 28)
        }
    }

    /// The string web views send, or nil for Rain's own.
    var userAgent: String? {
        switch self {
        case .rain: nil
        case let .preset(preset): preset.userAgent
        case let .custom(value): value
        }
    }

    /// A custom string: trimmed, 1–512 printable ASCII characters; nil when refused.
    static func custom(validating raw: String) -> SessionIdentity? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...512).contains(trimmed.utf8.count),
              trimmed.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) else { return nil }
        return .custom(trimmed)
    }

    fileprivate var stored: String {
        switch self {
        case .rain: "rain"
        case let .preset(preset): "preset:" + preset.rawValue
        case let .custom(value): "custom:" + value
        }
    }

    fileprivate init?(stored: String) {
        if stored == "rain" { self = .rain }
        else if stored.hasPrefix("preset:"), let preset = Preset(rawValue: String(stored.dropFirst(7))) { self = .preset(preset) }
        else if stored.hasPrefix("custom:"), let custom = Self.custom(validating: String(stored.dropFirst(7))) { self = custom }
        else { return nil }
    }
}

/// Saved identities per persisted session on this Mac (not synced); private sessions keep
/// theirs in memory only.
@MainActor
final class SessionIdentityStore {
    private let defaults: UserDefaults
    private var ephemeral: [UUID: SessionIdentity] = [:]

    init(defaults: UserDefaults) { self.defaults = defaults }

    func identity(for key: SpaceKey) -> SessionIdentity {
        switch key {
        case let .ephemeral(id): return ephemeral[id] ?? .rain
        case let .persisted(ref):
            return defaults.string(forKey: Self.key(ref)).flatMap(SessionIdentity.init(stored:)) ?? .rain
        }
    }

    func set(_ identity: SessionIdentity, for key: SpaceKey) {
        switch key {
        case let .ephemeral(id): ephemeral[id] = identity == .rain ? nil : identity
        case let .persisted(ref):
            if identity == .rain { defaults.removeObject(forKey: Self.key(ref)) }
            else { defaults.set(identity.stored, forKey: Self.key(ref)) }
        }
    }

    private static func key(_ ref: Session2SpaceRef) -> String {
        switch ref {
        case let .named(profileID, groupID): "sessionIdentity.\(profileID.uuidString).\(groupID.uuidString)"
        case let .default(profileID): "sessionIdentity.\(profileID.uuidString).default"
        }
    }
}
