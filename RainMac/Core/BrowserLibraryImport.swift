// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropModels

/// Which parts of an `ImportBatch` a profile import writes.
struct BrowserImportKinds: Equatable, Sendable {
    var bookmarks: Bool
    var readingList: Bool
    var history: Bool

    static let all = BrowserImportKinds(bookmarks: true, readingList: true, history: true)

    var importsAnything: Bool { bookmarks || readingList || history }
}

/// Rows written, rows left alone because the URL was already stored, and rows refused.
/// `imported` counts rows that remain after the history cap. `mergedRows` is how many
/// extra Safari-profile copies collapsed into one URL. `olderThanHistoryLimit` is rows
/// this import added that the cap then removed.
struct BrowserImportCounts: Equatable, Sendable {
    var imported: Int
    var skippedDuplicates: Int
    var rejected: Int
    var mergedRows: Int = 0
    var olderThanHistoryLimit: Int = 0

    static let zero = BrowserImportCounts(imported: 0, skippedDuplicates: 0, rejected: 0)

    mutating func add(_ other: BrowserImportCounts) {
        imported += other.imported
        skippedDuplicates += other.skippedDuplicates
        rejected += other.rejected
        mergedRows += other.mergedRows
        olderThanHistoryLimit += other.olderThanHistoryLimit
    }
}

enum BrowserImportKind: Equatable, Sendable {
    case bookmarks
    case readingList
    case history
}

/// Parser refusals tagged with the kind they came from. Only selected kinds are counted.
struct BrowserImportRejection: Equatable, Sendable {
    var kind: BrowserImportKind
    var count: Int
}

/// A file Rain has already validated. `rejections` replaces Raindrop's untyped skip list.
struct BrowserImportParse: Equatable, Sendable {
    var batch: ImportBatch
    var rejections: [BrowserImportRejection]
    var skippedByName: Int

    init(batch: ImportBatch, rejections: [BrowserImportRejection] = [], skippedByName: Int = 0) {
        self.batch = batch
        self.rejections = rejections
        self.skippedByName = skippedByName
    }
}

enum BrowserImportRules {
    /// Raindrop skips these before they become rows. Password and card files are not rows.
    static func rejectedRowCount(in skipped: [SkippedItem]) -> Int {
        skipped.reduce(into: 0) { count, item in
            switch item.reason {
            case .unsupportedScheme, .invalidURL:
                count += 1
            case .passwordsNotImported, .paymentCardsNotImported, .extensionsNotImported, .undecodableText:
                break
            }
        }
    }

    /// Counts typed refusals for the kinds the person selected.
    static func rejectedRowCount(in rejections: [BrowserImportRejection], kinds: BrowserImportKinds) -> Int {
        rejections.reduce(into: 0) { total, row in
            let selected: Bool
            switch row.kind {
            case .bookmarks: selected = kinds.bookmarks
            case .readingList: selected = kinds.readingList
            case .history: selected = kinds.history
            }
            if selected { total += row.count }
        }
    }

    /// One Rain profile receives every Safari profile bucket. Same stored URL: larger count, later visit.
    static func mergedHistory(_ grouped: [String: [ImportedHistoryVisit]]) -> [ImportedHistoryVisit] {
        var order: [String] = []
        var items: [String: ImportedHistoryVisit] = [:]
        for key in grouped.keys.sorted() {
            for visit in grouped[key] ?? [] {
                let id = visit.url.absoluteString
                guard var existing = items[id] else {
                    order.append(id)
                    items[id] = visit
                    continue
                }
                let count = max(existing.visitCount, visit.visitCount)
                if visit.lastVisit > existing.lastVisit {
                    existing = ImportedHistoryVisit(
                        url: visit.url,
                        title: visit.title,
                        visitCount: count,
                        lastVisit: visit.lastVisit
                    )
                } else {
                    existing = ImportedHistoryVisit(
                        url: existing.url,
                        title: existing.title,
                        visitCount: count,
                        lastVisit: existing.lastVisit
                    )
                }
                items[id] = existing
            }
        }
        return order.compactMap { items[$0] }
    }
}
