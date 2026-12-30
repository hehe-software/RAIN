// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

extension NewLogin: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "NewLogin(<redacted>)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [] as [Mirror.Child]) }
}

enum PasswordImportError: Error, LocalizedError {
    case unsupportedHeaders, malformedCSV, unreadable, tooLarge, missingPasswords, ambiguousPasswords, unsafeZIP
    var errorDescription: String? {
        switch self {
        case .unsupportedHeaders: "Choose a CSV with URL, username (or email), and password columns."
        case .malformedCSV: "The CSV is malformed or isn't UTF-8. Export a new CSV and try again."
        case .unreadable: "The export file couldn't be read."
        case .tooLarge: "This export is too large. Choose a file no larger than 50 MB."
        case .unsafeZIP: "This ZIP is malformed or uses an unsupported archive format. Export a CSV and try again."
        case .missingPasswords: "This ZIP doesn't contain Passwords.csv."
        case .ambiguousPasswords: "This ZIP contains more than one Passwords.csv. Choose a single export."
        }
    }
}

struct PasswordImportSkipped: Sendable, Equatable {
    var cards = 0
    var notes = 0
    var identities = 0
    var codes = 0
    var other = 0
    var total: Int { cards + notes + identities + codes + other }
}

struct PasswordCSVResult: Sendable {
    var logins: [NewLogin] = []
    var valid = 0
    var invalid = 0
    var skipped = PasswordImportSkipped()
}

/// RFC 4180 scanner. Unused field values (notes, payment data, OTP secrets) are
/// scanned only for CSV framing, never decoded or retained as strings.
enum PasswordCSVImporter {
    static let maximumBytes = 50 * 1_024 * 1_024

    static func parse(_ data: Data) throws -> PasswordCSVResult {
        guard data.count <= maximumBytes else { throw PasswordImportError.tooLarge }
        return try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var cursor = bytes.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
            let header = try row(bytes, cursor: &cursor, capture: nil).map { $0.text.lowercased().trimmingCharacters(in: .whitespaces) }
            guard !header.isEmpty, Set(header).count == header.count else { throw PasswordImportError.unsupportedHeaders }
            func column(_ names: [String]) -> Int? { names.compactMap { header.firstIndex(of: $0) }.first }
            guard let url = column(["url", "login_uri", "website", "website_url", "web site", "origin"]),
                  let password = column(["password", "login_password", "pwd"]),
                  let username = column(["username", "login_username", "login name", "login", "email"]) else { throw PasswordImportError.unsupportedHeaders }
            let email = column(["email"])
            let type = column(["type", "item_type"])
            let codeColumns = Set(header.indices.filter { ["otpauth", "totp", "login_totp", "otpsecret", "otp"].contains(header[$0]) })
            let capture = Set([url, password, username] + [email, type].compactMap { $0 })
            let bitwarden = header.contains("login_uri")
            var result = PasswordCSVResult()
            var rows = 0
            while cursor < bytes.count {
                try Task.checkCancellation()
                let fields = try row(bytes, cursor: &cursor, capture: capture)
                if fields.count == 1 && !fields[0].present && !fields[0].quoted { continue }
                rows += 1
                guard rows <= 100_000 else { throw PasswordImportError.tooLarge }
                guard fields.count == header.count else { result.invalid += 1; continue }
                func value(_ index: Int?) -> String { index.map { fields[$0].text } ?? "" }
                let kind = value(type).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
                // Classify before interpreting the origin, username or password.
                switch kind {
                case "card", "creditcard", "payment", "paymentcard", "3": result.skipped.cards += 1; continue
                case "note", "notes", "securenote", "2": result.skipped.notes += 1; continue
                case "identity", "identities", "4": result.skipped.identities += 1; continue
                case "totp", "otp", "code": result.skipped.codes += 1; continue
                default: break
                }
                if bitwarden && kind != "login" { result.skipped.other += 1; continue }
                if header.contains("vault") && type != nil && kind != "login" {
                    result.skipped.other += 1; continue
                }
                if !kind.isEmpty && !["login", "password", "1"].contains(kind) {
                    result.skipped.other += 1; continue
                }
                if value(url).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "http://sn" {
                    result.skipped.notes += 1; continue
                }
                result.skipped.codes += codeColumns.filter { fields[$0].present }.count
                // A login saved for several sites is one login for each of them in Rain. App
                // addresses ("androidapp://") beside a site's are left out.
                var origins: [LoginOrigin] = []
                for address in addresses(in: value(url)) {
                    if let origin = LoginOrigin(imported: address), !origins.contains(origin) { origins.append(origin) }
                }
                guard !origins.isEmpty, !value(password).isEmpty else {
                    result.invalid += 1; continue
                }
                let user = value(username).isEmpty ? value(email) : value(username)
                for origin in origins {
                    result.logins.append(NewLogin(origin: origin, username: user, password: value(password)))
                    result.valid += 1
                }
            }
            return result
        }
    }

    /// Bitwarden and Proton Pass put every address of a login in one cell, joined by "," or
    /// ", ". A comma can also belong to an address's path or query, so it only starts a new
    /// address before a scheme, or while the address so far is just a host.
    private static func addresses(in cell: String) -> [String] {
        var result: [String] = []
        for piece in cell.split(separator: ",", omittingEmptySubsequences: false) {
            let text = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasScheme = text.range(of: "^[A-Za-z][A-Za-z0-9+.-]*://", options: .regularExpression) != nil
            if let last = result.last, !hasScheme {
                let rest = last.range(of: "://").map { last[$0.upperBound...] } ?? last[...]
                if rest.contains(where: { "/?#".contains($0) }) {
                    result[result.count - 1] = last + "," + piece
                    continue
                }
            }
            result.append(text)
        }
        return result
    }

    private struct Field { var text: String; var present: Bool; var quoted: Bool }

    private static func row(_ bytes: UnsafeBufferPointer<UInt8>, cursor: inout Int, capture: Set<Int>?) throws -> [Field] {
        var fields: [Field] = []
        while true {
            let keep = capture?.contains(fields.count) ?? true
            var content: [UInt8] = []
            var present = false
            var quoted = false
            if cursor < bytes.count, bytes[cursor] == 34 {
                quoted = true // An explicitly quoted empty field is a record, not a blank line.
                cursor += 1
                var closed = false
                while cursor < bytes.count {
                    let byte = bytes[cursor]; cursor += 1
                    if byte == 34 {
                        if cursor < bytes.count, bytes[cursor] == 34 {
                            cursor += 1; present = true
                            if keep { content.append(34) }
                        } else { closed = true; break }
                    } else {
                        present = true
                        if keep { content.append(byte) }
                    }
                }
                guard closed else { throw PasswordImportError.malformedCSV }
                if cursor < bytes.count, ![UInt8(44), 13, 10].contains(bytes[cursor]) { throw PasswordImportError.malformedCSV }
            } else {
                while cursor < bytes.count, ![UInt8(44), 13, 10].contains(bytes[cursor]) {
                    let byte = bytes[cursor]; cursor += 1
                    guard byte != 34 else { throw PasswordImportError.malformedCSV }
                    present = true
                    if keep { content.append(byte) }
                }
            }
            guard let text = String(bytes: content, encoding: .utf8) else { throw PasswordImportError.malformedCSV }
            fields.append(Field(text: text, present: present, quoted: quoted))
            // Bound even an adversarial header / excessively wide row.
            guard fields.count <= 512 else { throw PasswordImportError.malformedCSV }
            if cursor >= bytes.count { return fields }
            let delimiter = bytes[cursor]; cursor += 1
            if delimiter == 44 { continue }
            if delimiter == 13, cursor < bytes.count, bytes[cursor] == 10 { cursor += 1 }
            return fields
        }
    }
}
