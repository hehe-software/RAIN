// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Native configuration passed to the isolated dark mode engine.
/// `mode` is "on", "auto", or "off". `mainFix` contains JSON values only.
/// `ignoreNative` darkens a page even when it renders dark itself (a site set to On);
/// it appears in the JSON only when true.
public struct DarkModeConfig: Codable {
    public var mode: String
    public var theme: WebsiteDarkTheme
    public var themes: [String: WebsiteDarkTheme]
    public var motion: Bool
    public var mainFix: [String: Any]?
    public var handler: String
    public var document: String
    public var ignoreNative: Bool

    public init(mode: String, theme: WebsiteDarkTheme,
                themes: [String: WebsiteDarkTheme] = Dictionary(uniqueKeysWithValues: WebsiteDarkTheme.all.map { ($0.id, $0) }),
                motion: Bool, mainFix: [String: Any]? = nil, handler: String, document: String, ignoreNative: Bool = false) {
        self.mode = mode; self.theme = theme; self.themes = themes
        self.motion = motion; self.mainFix = mainFix; self.handler = handler; self.document = document
        self.ignoreNative = ignoreNative
    }

    // Keep the same JSONSerialization path as the app's config() dictionary.
    public var json: [String: Any] {
        var json: [String: Any] = ["mode": mode, "theme": theme.json, "themes": themes.mapValues(\.json),
                                   "motion": motion, "mainFix": mainFix as Any? ?? NSNull(),
                                   "handler": handler, "document": document]
        if ignoreNative { json["ignoreNative"] = true }
        return json
    }

    private enum CodingKeys: String, CodingKey { case mode, theme, themes, motion, mainFix, handler, document, ignoreNative }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decode(String.self, forKey: .mode)
        theme = try c.decode(WebsiteDarkTheme.self, forKey: .theme)
        themes = try c.decode([String: WebsiteDarkTheme].self, forKey: .themes)
        motion = try c.decode(Bool.self, forKey: .motion)
        mainFix = try c.decodeIfPresent([String: JSONValue].self, forKey: .mainFix)?.mapValues(\.value)
        handler = try c.decode(String.self, forKey: .handler)
        document = try c.decode(String.self, forKey: .document)
        ignoreNative = try c.decodeIfPresent(Bool.self, forKey: .ignoreNative) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mode, forKey: .mode)
        try c.encode(theme, forKey: .theme)
        try c.encode(themes, forKey: .themes)
        try c.encode(motion, forKey: .motion)
        if let mainFix {
            // JSONSerialization validates the raw object and preserves booleans,
            // numbers, nulls, arrays and nested dictionaries without stringifying.
            let data = try JSONSerialization.data(withJSONObject: mainFix)
            try c.encode(JSONDecoder().decode([String: JSONValue].self, from: data), forKey: .mainFix)
        } else {
            try c.encodeNil(forKey: .mainFix)
        }
        try c.encode(handler, forKey: .handler)
        try c.encode(document, forKey: .document)
        if ignoreNative { try c.encode(true, forKey: .ignoreNative) }
    }
}

private enum JSONValue: Codable {
    case null, bool(Bool), integer(Int64), unsigned(UInt64), number(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .integer(v) }
        else if let v = try? c.decode(UInt64.self) { self = .unsigned(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .integer(let v): try c.encode(v)
        case .unsigned(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    var value: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let v): return v
        case .integer(let v): return v
        case .unsigned(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        case .array(let v): return v.map(\.value)
        case .object(let v): return v.mapValues(\.value)
        }
    }
}
