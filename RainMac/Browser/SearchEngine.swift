// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

enum SearchEngine: String, CaseIterable, Codable {
    case duckDuckGo
    case google
    case bing
    case startpage

    static let defaultsKey = "browser_search_engine"

    static var current: SearchEngine {
        get {
            guard let raw = TestHostIsolation.defaults.string(forKey: defaultsKey),
                  let engine = SearchEngine(rawValue: raw) else {
                return .duckDuckGo
            }
            return engine
        }
        set {
            TestHostIsolation.defaults.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    var displayName: String {
        switch self {
        case .duckDuckGo: "DuckDuckGo"
        case .google: "Google"
        case .bing: "Bing"
        case .startpage: "Startpage"
        }
    }

    var homeURL: URL {
        switch self {
        case .duckDuckGo: URL(string: "https://duckduckgo.com")!
        case .google: URL(string: "https://www.google.com")!
        case .bing: URL(string: "https://www.bing.com")!
        case .startpage: URL(string: "https://www.startpage.com")!
        }
    }

    func queryURL(_ query: String) -> URL {
        var components: URLComponents
        let queryName: String
        switch self {
        case .duckDuckGo:
            components = URLComponents(string: "https://duckduckgo.com/")!
            queryName = "q"
        case .google:
            components = URLComponents(string: "https://www.google.com/search")!
            queryName = "q"
        case .bing:
            components = URLComponents(string: "https://www.bing.com/search")!
            queryName = "q"
        case .startpage:
            components = URLComponents(string: "https://www.startpage.com/sp/search")!
            queryName = "query"
        }
        components.queryItems = [URLQueryItem(name: queryName, value: query)]
        return components.url!
    }
}
