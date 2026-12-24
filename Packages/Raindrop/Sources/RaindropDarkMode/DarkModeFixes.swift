// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Immutable, pre-indexed local fixes. Parsing never runs on the main thread.
public final class DarkModeFixes: @unchecked Sendable {
    private let fixes: [String: Any]
    private let wildcards: [(String, NSRegularExpression)]
    public init(fixes: [String: Any], wildcardOrder: [String]? = nil) {
        self.fixes = fixes
        let keys = wildcardOrder ?? fixes.keys.filter { $0.contains("*") }.sorted()
        let order = Dictionary(uniqueKeysWithValues: keys.enumerated().map { ($0.element, $0.offset) })
        wildcards = keys.sorted {
            let a = $0.filter { $0 != "*" }.count, b = $1.filter { $0 != "*" }.count
            return a == b ? order[$0, default: 0] < order[$1, default: 0] : a > b
        }.compactMap { key in
            let pattern = "^" + key.components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:)).joined(separator: "[a-z0-9.-]*") + "$"
            return (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)).map { (key, $0) }
        }
    }
    private static let bundled = Task.detached(priority: .userInitiated) {
        guard let url = Bundle.module.url(forResource: "dark-fixes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fixes = json["fixes"] as? [String: Any] else { return DarkModeFixes(fixes: [:]) }
        // JavaScript's stable specificity sort breaks ties in JSON insertion order.
        let positions: [(key: String, specificity: Int, position: Int)] = fixes.keys.filter { $0.contains("*") }.map { key in
            let needle = Data("\"\(key)\":".utf8)
            let position = data.range(of: needle)?.lowerBound ?? data.endIndex
            return (key, key.filter { $0 != "*" }.count, position)
        }
        let keys = positions.sorted {
            $0.specificity == $1.specificity ? $0.position < $1.position : $0.specificity > $1.specificity
        }.map(\.key)
        return DarkModeFixes(fixes: fixes, wildcardOrder: keys)
    }
    public static func preload() { _ = bundled }
    public static func load() async -> DarkModeFixes { await bundled.value }

    public func match(host: String) -> Any? {
        var original = host.lowercased()
        if original.hasSuffix(".") { original.removeLast() }
        let host = original.hasPrefix("www.") ? String(original.dropFirst(4)) : original
        guard !host.isEmpty else { return nil }
        let parts = host.components(separatedBy: ".")
        if parts.count > 1 {
            for i in 0..<(parts.count - 1) {
                let candidate = parts[i...].joined(separator: ".")
                if let fix = fixes[candidate] ?? fixes["www." + candidate] { return fix }
            }
        }
        for (key, regex) in wildcards {
            if [original, host].contains(where: { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) {
                return fixes[key]
            }
        }
        return nil
    }
}
