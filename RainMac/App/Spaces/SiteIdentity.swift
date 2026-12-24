// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Registrable domain (eTLD+1) from the bundled Public Suffix List.
///
/// The list is the complete file, ICANN and private sections, loaded once.
/// `static let` initialization is thread-safe. Shields keeps its own trimmed
/// `PublicSuffix` and does not call this type.
enum SiteIdentity {
    /// Same registrable domain, or the same exact host for an IP, `localhost`,
    /// or a host that is itself a public suffix.
    static func sameSite(_ leftHost: String, _ rightHost: String) -> Bool {
        let left = siteKey(host: leftHost)
        let right = siteKey(host: rightHost)
        guard !left.isEmpty, !right.isEmpty else { return false }
        return left == right
    }

    /// Whether the bundled list loaded. Without it every host collapses to its last two
    /// labels, so callers that share secrets across a site fall back to exact hosts.
    static var hasSuffixList: Bool { list.exact.contains("com") && list.exact.contains("github.io") }

    /// The site key for `host`: eTLD+1, or the host itself when no registrable domain exists.
    static func siteKey(host raw: String) -> String {
        let host = normalizedHost(raw) ?? ""
        guard !host.isEmpty else { return "" }
        if host == "localhost" || isIPAddress(host) { return host }
        let labels = host.split(separator: ".").map(String.init)
        guard !labels.isEmpty else { return host }
        let suffixLength = list.publicSuffixLength(labels)
        guard suffixLength < labels.count else { return host }
        return labels.suffix(suffixLength + 1).joined(separator: ".")
    }

    /// One ASCII representation for URL hosts, bare service identifiers and PSL labels.
    static func normalizedHost(_ raw: String) -> String? {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
            host.removeFirst()
            host.removeLast()
        }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        if host.contains(":") {
            guard let address = URL(string: "https://[" + host + "]")?.host,
                  address.unicodeScalars.allSatisfy({ $0.isASCII }) else { return nil }
            return address.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        }
        guard !host.contains(where: \.isWhitespace),
              host.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\@?#%")) == nil,
              let ascii = URL(string: "https://" + host)?.host,
              ascii.unicodeScalars.allSatisfy({ $0.isASCII }) else { return nil }
        return ascii.lowercased()
    }

    private static func isIPAddress(_ host: String) -> Bool {
        if host.contains(":") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part) else { return false }
            return value <= 255
        }
    }

    /// Parsed once. The first caller loads the bundled list; later callers share it.
    private static let list: SuffixList = {
        guard let url = bundledListURL(),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return SuffixList(exact: [], wildcards: [], exceptions: [])
        }
        return SuffixList.parse(text)
    }()

    private static func bundledListURL() -> URL? {
        let name = "public_suffix_list"
        if let url = Bundle.main.url(forResource: name, withExtension: "dat") { return url }
        return Bundle.main.url(forResource: name, withExtension: "dat", subdirectory: "Resources")
    }

    private struct SuffixList: Sendable {
        var exact: Set<String>
        var wildcards: Set<String>
        var exceptions: Set<String>

        static func parse(_ text: String) -> SuffixList {
            var exact: Set<String> = []
            var wildcards: Set<String> = []
            var exceptions: Set<String> = []
            exact.reserveCapacity(8_000)
            for line in text.split(whereSeparator: \.isNewline) {
                let rule = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if rule.isEmpty || rule.hasPrefix("//") { continue }
                if rule.hasPrefix("!") {
                    if let domain = normalizedRule(String(rule.dropFirst())) { exceptions.insert(domain) }
                } else if rule.hasPrefix("*.") {
                    if let domain = normalizedRule(String(rule.dropFirst(2))) { wildcards.insert(domain) }
                } else if rule == "*" {
                    wildcards.insert("")
                } else {
                    if let domain = normalizedRule(rule) { exact.insert(domain) }
                }
            }
            return SuffixList(exact: exact, wildcards: wildcards, exceptions: exceptions)
        }

        /// Normalize each label once while loading, retaining wildcard/exception syntax above.
        private static func normalizedRule(_ rule: String) -> String? {
            let labels = rule.split(separator: ".", omittingEmptySubsequences: false)
            let normalized = labels.compactMap { SiteIdentity.normalizedHost(String($0)) }
            guard normalized.count == labels.count else { return nil }
            return normalized.joined(separator: ".")
        }

        /// Label count of the public suffix. An exception prevails; otherwise the longest match.
        /// No match uses the implicit `*` rule (the rightmost label).
        func publicSuffixLength(_ labels: [String]) -> Int {
            var bestException = 0
            var bestNormal = 0
            for start in labels.indices {
                let length = labels.count - start
                let suffix = labels[start...].joined(separator: ".")
                if exceptions.contains(suffix) {
                    bestException = max(bestException, length)
                }
                if exact.contains(suffix) {
                    bestNormal = max(bestNormal, length)
                }
                let remainder = start + 1 < labels.count
                    ? labels[(start + 1)...].joined(separator: ".")
                    : ""
                if wildcards.contains(remainder) {
                    bestNormal = max(bestNormal, length)
                }
            }
            if bestException > 0 {
                return max(bestException - 1, 0)
            }
            if bestNormal > 0 {
                return bestNormal
            }
            return min(1, labels.count)
        }
    }
}
