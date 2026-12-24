// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RaindropImport
import RaindropModels
import XCTest

final class SafariArchiveImporterTests: XCTestCase {
    func testLimitsMatchTheContract() {
        XCTAssertEqual(SafariArchiveImporter.maxArchiveEntries, 100)
        XCTAssertEqual(SafariArchiveImporter.maxUncompressedBytesPerEntry, 50 * 1024 * 1024)
        XCTAssertEqual(SafariArchiveImporter.maxTotalUncompressedBytes, 200 * 1024 * 1024)
        XCTAssertEqual(SafariArchiveImporter.maxHistoryItems, 500_000)
    }

    func testLocalizedHistoryProfilesAndBookmarks() throws {
        let batch = try importZip(entries: [
            ("Lesezeichen.html", try Fixture.data("lesezeichen.html")),
            ("Verlauf.json", try Fixture.data("verlauf.json")),
            ("Verlauf_Arbeit.json", try Fixture.data("verlauf-arbeit.json")),
        ])
        guard case .safariArchive(let name, let version) = batch.source else {
            return XCTFail("expected a Safari archive, got \(batch.source)")
        }
        XCTAssertEqual(name, "Safari")
        XCTAssertEqual(version, "18.2")
        XCTAssertEqual(batch.bookmarks.map(\.title), ["Zeichen"])
        XCTAssertEqual(batch.readingList.map(\.title), ["Lesen"])
        XCTAssertEqual(Set(batch.historyByProfile.keys), ["", "Arbeit"])
        let personal = try XCTUnwrap(batch.historyByProfile[""])
        XCTAssertEqual(personal.map { $0.url.host() }, ["de.example"])
        let work = try XCTUnwrap(batch.historyByProfile["Arbeit"])
        XCTAssertEqual(work.map(\.visitCount), [4])
        XCTAssertEqual(work.map { $0.url.host() }, ["arbeit.example"])
    }

    func testProfileSuffixWithoutADefaultFile() throws {
        let batch = try importZip(entries: [
            ("History_Work.json", try Fixture.data("history-work.json")),
            ("History_Home.json", try Fixture.data("history-home.json")),
        ])
        XCTAssertNil(batch.historyByProfile[""])
        XCTAssertEqual(Set(batch.historyByProfile.keys), ["Work", "Home"])
        XCTAssertEqual(batch.historyByProfile["Work"]?.first?.url.host(), "work.example")
        XCTAssertEqual(batch.historyByProfile["Home"]?.first?.visitCount, 3)
    }

    func testPasswordsAndPaymentCardsNeverSurface() throws {
        let sentinels = [
            "SENTINEL-PASSWORD-r4in-9f3c2a",
            "SENTINEL-OTP-secret-aa11",
            "SENTINEL-CARD-9911223344556677",
            "SENTINEL-CARDNAME-do-not-keep",
            "SENTINEL-CARDHOLDER-do-not-keep",
            "SENTINEL-CARD-LOCALIZED-778899",
            "SENTINEL-CARDHOLDER-LOCALIZED",
            "SENTINEL-EXTENSION-do-not-keep",
            "SENTINEL-DEVELOPER-do-not-keep",
            "SENTINEL-EXTENSION-ID-do-not-keep",
        ]
        do {
            let batch = try importZip(entries: [
                ("Bookmarks.html", try Fixture.data("secrets-bookmarks.html")),
                ("Passwords.csv", try Fixture.data("passwords.csv")),
                ("PaymentCards.json", try Fixture.data("payment-cards.json")),
                ("Zahlungskarten.json", try Fixture.data("zahlungskarten.json")),
                ("Extensions.json", try Fixture.data("extensions.json")),
            ])
            XCTAssertEqual(batch.bookmarks.map(\.title), ["Public"])
            XCTAssertTrue(batch.skipped.contains { $0.reason == .passwordsNotImported && $0.entryName == "Passwords.csv" })
            XCTAssertTrue(batch.skipped.contains { $0.reason == .paymentCardsNotImported && $0.entryName == "PaymentCards.json" })
            XCTAssertTrue(batch.skipped.contains { $0.reason == .paymentCardsNotImported && $0.entryName == "Zahlungskarten.json" })
            XCTAssertTrue(batch.skipped.contains { $0.reason == .extensionsNotImported })
            let text = surface(batch)
            for sentinel in sentinels {
                XCTAssertFalse(text.contains(sentinel), sentinel)
            }
        } catch {
            let text = String(reflecting: error) + "\n" + error.localizedDescription
            for sentinel in sentinels {
                XCTAssertFalse(text.contains(sentinel), sentinel)
            }
            XCTFail("import failed: \(error)")
        }
    }

    func testLoadFailuresAreSkippedAndDuplicatesMerge() throws {
        let batch = try importZip(entries: [
            ("History.json", try Fixture.data("history-merge.json")),
        ])
        let visits = try XCTUnwrap(batch.historyByProfile[""])
        XCTAssertEqual(visits.count, 2)
        let merged = try XCTUnwrap(visits.first { URLNormalizer.dedupeKey($0.url) == "https://example.com/a" })
        XCTAssertEqual(merged.visitCount, 9)
        XCTAssertEqual(merged.title, "New")
        XCTAssertEqual(merged.lastVisit, Date(timeIntervalSince1970: 5))
        let slashed = try XCTUnwrap(visits.first { URLNormalizer.dedupeKey($0.url) == "https://example.com/a/" })
        XCTAssertEqual(slashed.title, "Slash")
        XCTAssertEqual(slashed.visitCount, 1)
        XCTAssertFalse(visits.contains { $0.url.host() == "fail.example" })
        XCTAssertFalse(visits.contains { $0.url.scheme == "ftp" })
        XCTAssertTrue(batch.skipped.contains { $0.reason == .unsupportedScheme("ftp:") })
        XCTAssertFalse(surface(batch).contains("fail.example"))
    }

    func testTooManyEntries() throws {
        let entries = (0..<101).map { index in
            (name: "note-\(index).txt", data: Data("x".utf8))
        }
        let url = try makeZip(entries: entries)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: url)) { error in
            XCTAssertEqual(error as? ImportError, .tooManyEntries(limit: 100))
            XCTAssertTrue(error.localizedDescription.contains("100"))
        }
    }

    func testEntryTooLargeBeforeInflate() throws {
        let limit = SafariArchiveImporter.maxUncompressedBytesPerEntry
        let url = try makeZeroZip(entries: [("huge.bin", limit + 1)])
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: url)) { error in
            XCTAssertEqual(error as? ImportError, .entryTooLarge(limit: limit))
            XCTAssertTrue(error.localizedDescription.contains(String(limit)))
        }
    }

    func testTotalUncompressedTooLargeBeforeInflate() throws {
        let perEntry = SafariArchiveImporter.maxUncompressedBytesPerEntry
        let total = SafariArchiveImporter.maxTotalUncompressedBytes
        var entries = (0..<4).map { (name: "part\($0).json", uncompressed: perEntry) }
        entries.append((name: "tail.json", uncompressed: 1))
        let url = try makeZeroZip(entries: entries)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: url)) { error in
            XCTAssertEqual(error as? ImportError, .uncompressedTooLarge(limit: total))
            XCTAssertTrue(error.localizedDescription.contains(String(total)))
        }
    }

    func testTooManyHistoryItems() throws {
        let count = SafariArchiveImporter.maxHistoryItems + 1
        var json = #"{"metadata":{"browser_name":"Safari","browser_version":"18.2","data_type":"history","export_time_usec":1,"schema_version":1},"history":["#
        let item = #"{"url":"https://e.test/","time_usec":1,"visits_count":1}"#
        json.reserveCapacity(json.count + count * (item.count + 1) + 2)
        for index in 0..<count {
            if index > 0 { json.append(",") }
            json.append(item)
        }
        json.append("]}")
        let url = try makeZip(entries: [("History.json", Data(json.utf8))])
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: url)) { error in
            XCTAssertEqual(
                error as? ImportError,
                .tooManyHistoryItems(limit: SafariArchiveImporter.maxHistoryItems)
            )
        }
    }

    func testCorruptAndTruncatedArchives() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("raindrop-missing-\(UUID().uuidString).zip")
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: missing)) { error in
            XCTAssertEqual(error as? ImportError, .unreadableFile)
        }

        let garbage = FileManager.default.temporaryDirectory
            .appendingPathComponent("raindrop-garbage-\(UUID().uuidString).zip")
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: garbage)
        defer { try? FileManager.default.removeItem(at: garbage) }
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: garbage)) { error in
            XCTAssertEqual(error as? ImportError, .corruptArchive)
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }

        let whole = try makeZip(entries: [("Bookmarks.html", Data("<DL><p></DL>".utf8))])
        defer { try? FileManager.default.removeItem(at: whole) }
        let bytes = try Data(contentsOf: whole)
        let truncatedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("raindrop-truncated-\(UUID().uuidString).zip")
        try bytes.prefix(max(1, bytes.count / 2)).write(to: truncatedURL)
        defer { try? FileManager.default.removeItem(at: truncatedURL) }
        XCTAssertThrowsError(try SafariArchiveImporter.importArchive(at: truncatedURL)) { error in
            XCTAssertEqual(error as? ImportError, .corruptArchive)
        }
    }
}
