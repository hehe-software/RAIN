// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CryptoKit
import Foundation
import Observation
import OSLog

nonisolated struct ListStat: Sendable, Equatable, Codable {
    var sourceRules: Int
    var safariRules: Int
    var groups: Int
    /// Block actions in the converted list. Absent on indexes written before the gate.
    var blockActions: Int? = nil
}

actor FilterCompiler {
    @MainActor
    @Observable
    final class State {
        static let shared = State()
        var isCompiling = false
        var lastCompiled: Date?
        var listStats: [String: ListStat] = [:]
        var lastError: String?
    }

    static let shared = FilterCompiler()
    static let safariRuleCap = 150_000

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "FilterCompiler")
    private var inFlight: Task<Bool, Never>?
    private var queued: [FilterListEntry]?
    private var baselineBlockCounts: [String: Int] = [:]

    /// Test seam. The next compile of each id fails once, then the id is removed. Empty in production.
    static var failNextListCompile: Set<String> = []
    /// Test seam. Replaces the bundled block-count floor for these list ids. Nil in production.
    static var blockFloorOverride: [String: Int]?

    /// True when this call wrote a new compiled index. False when the source fingerprint was unchanged.
    func compile(entries: [FilterListEntry]) async -> Bool {
        if let inFlight {
            queued = entries
            return await inFlight.value
        }
        let task = Task { [entries] () -> Bool in
            var current = entries
            var compiled = false
            while true {
                if await self.compileOnce(current) {
                    compiled = true
                }
                if let next = self.queued {
                    self.queued = nil
                    current = next
                } else {
                    break
                }
            }
            return compiled
        }
        inFlight = task
        let compiled = await task.value
        inFlight = nil
        return compiled
    }

    /// Uncached runtime lists must not hold back downloaded lists or the bundled pair.
    nonisolated func availableEntries(_ entries: [FilterListEntry]) -> [FilterListEntry] {
        entries.filter { Self.requiresBlockGate($0.id) || sourceText($0.id) != nil }
    }

    nonisolated private func sourceText(_ id: String) -> String? {
        // Missing or unreadable required downloads must follow the kept/baseline
        // path, and must not fingerprint or rebuild engines from substitute bytes.
        try? String(contentsOf: BrowserFilterStorage.listTextURL(id), encoding: .utf8)
    }

    private func compileOnce(_ requestedEntries: [FilterListEntry]) async -> Bool {
        let entries = availableEntries(requestedEntries)
        let start = Date()
        await MainActor.run {
            State.shared.isCompiling = true
            State.shared.lastError = nil
        }
        defer {
            Task { @MainActor in
                State.shared.isCompiling = false
            }
        }

        let fingerprint = sourceFingerprint(entries: entries)
        if var index = CompiledRuleIndex.load(),
           index.fingerprint == fingerprint,
           index.covers(entries.map(\.id)),
           !index.identifiers.isEmpty {
            var staged = index.byList
            var stats = index.listStats ?? [:]
            let guarded = await guardRequiredLists(&staged, stats: &stats, entries: entries)
            if guarded.safe, !guarded.replaced {
                logger.info("compile skipped, fingerprint unchanged")
                FilterLog.log("browser-filters", "compile skipped (unchanged)")
                let compiledAt = index.compiledAt ?? Self.indexModificationDate()
                await MainActor.run {
                    if let stats = index.listStats {
                        State.shared.listStats = stats
                    }
                    if State.shared.lastCompiled == nil {
                        State.shared.lastCompiled = compiledAt
                    }
                }
                return false
            }
            if guarded.safe {
                index.byList = staged
                index.identifiers = Self.orderedIdentifiers(staged, entries: entries)
                index.listStats = stats
                index.compiledAt = Date()
                do {
                    try index.save()
                } catch {
                    let message = "index \(error.localizedDescription)"
                    await publishState(stats: stats, compiledAt: nil, error: message)
                    FilterLog.log("browser-filters", message)
                    return false
                }
                await publishState(stats: stats, compiledAt: index.compiledAt, error: nil)
                return true
            }
        }

        let previous = CompiledRuleIndex.load()
        var index = previous ?? CompiledRuleIndex(identifiers: [], byList: [:], fingerprint: nil)
        let previousByList = previous?.byList ?? [:]
        let previousIDs = Set(previousByList.values.flatMap { $0 })
        var staged = previousByList
        var stats = previous?.listStats ?? [:]
        var errors: [String] = []
        var introduced: [String] = []
        var gateRejected: Set<String> = []
        var failedLists: Set<String> = []

        for entry in entries {
            switch await compileList(entry, previousIDs: previousIDs) {
            case .compiled(let ids, let stat, let newIDs):
                staged[entry.id] = ids
                stats[entry.id] = stat
                introduced.append(contentsOf: newIDs)
            case .failed(let message):
                errors.append(message)
                failedLists.insert(entry.id)
            case .rejected(let message):
                errors.append(message)
                gateRejected.insert(entry.id)
            }
        }

        let enabledIDs = Set(entries.map(\.id))
        staged = staged.filter { enabledIDs.contains($0.key) }
        if !entries.isEmpty {
            for entry in entries where staged[entry.id]?.isEmpty != false && !Self.requiresBlockGate(entry.id) {
                if let baseline = await retainedBaselineIdentifier(entry.id) {
                    staged[entry.id] = [baseline]
                }
            }
        }
        _ = await guardRequiredLists(&staged, stats: &stats, entries: entries)
        let missing = entries.map(\.id).filter {
            staged[$0] == nil || (staged[$0]?.isEmpty == true && stats[$0]?.safariRules != 0)
        }
        if !missing.isEmpty {
            await removeIntroduced(introduced, keeping: previousIDs)
            let errorText = errors.isEmpty ? "incomplete \(missing.joined(separator: ","))" : errors.joined(separator: "; ")
            await publishState(stats: previous?.listStats ?? [:], compiledAt: nil, error: errorText)
            FilterLog.log("browser-filters", "compile kept the previous generation")
            return false
        }

        let keep = Set(staged.values.flatMap { $0 })
        let stagedIDs = staged.values.flatMap { $0 }
        for identifier in stagedIDs {
            guard await ContentRuleListIO.lookUp(identifier: identifier) != nil else {
                await removeIntroduced(introduced, keeping: previousIDs)
                let message = "unresolved \(identifier)"
                await publishState(stats: previous?.listStats ?? [:], compiledAt: nil, error: message)
                FilterLog.log("browser-filters", message)
                return false
            }
        }
        index.byList = staged
        index.identifiers = stagedIDs
        index.listStats = stats
        index.compiledAt = Date()
        do {
            try index.save()
        } catch {
            await removeIntroduced(introduced, keeping: previousIDs)
            let message = "index \(error.localizedDescription)"
            await publishState(stats: previous?.listStats ?? [:], compiledAt: nil, error: message)
            FilterLog.log("browser-filters", message)
            return false
        }
        let available = await ContentRuleListIO.availableIdentifiers()
        for identifier in available where Self.replacesOnRefresh(identifier) && !keep.contains(identifier) {
            await ContentRuleListIO.remove(identifier: identifier)
        }

        let textsReady = entries.allSatisfy {
            sourceText($0.id) != nil
        }
        // A required list that failed to read, convert or compile keeps the current engines.
        // The source fingerprint is recorded only after those engines rebuild. Saving it
        // on the failed attempt makes the next identical download, or HTTP 304, take the
        // unchanged-fingerprint return and leave the engines stale.
        let requiredListFailed = failedLists.contains(where: Self.requiresBlockGate)
        if gateRejected.isEmpty, !requiredListFailed, textsReady,
           await serializeEngines(entries: entries) {
            index.fingerprint = fingerprint
            do {
                try index.save()
            } catch {
                let message = "index \(error.localizedDescription)"
                logger.error("\(message, privacy: .public)")
                FilterLog.log("browser-filters", message)
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        let wall = "compile wall \(Int(elapsed * 1000))ms lists=\(entries.count) ids=\(index.identifiers.count)"
        logger.info("\(wall, privacy: .public)")
        FilterLog.log("browser-filters", wall)

        let errorText = errors.isEmpty ? nil : errors.joined(separator: "; ")
        await publishState(stats: stats, compiledAt: Date(), error: errorText)
        return true
    }

    private enum ListCompile {
        case compiled(ids: [String], stat: ListStat, introduced: [String])
        case failed(String)
        case rejected(String)
    }

    /// Cached or previous EasyList/EasyPrivacy generations must pass the block-count gate before publish.
    func protectedIndex(entries requestedEntries: [FilterListEntry]) async -> CompiledRuleIndex? {
        let entries = availableEntries(requestedEntries)
        guard var index = CompiledRuleIndex.load(), !index.identifiers.isEmpty else { return nil }
        var staged = index.byList
        var stats = index.listStats ?? [:]
        let guarded = await guardRequiredLists(&staged, stats: &stats, entries: entries)
        guard guarded.safe else { return nil }
        if guarded.replaced {
            index.byList = staged
            index.identifiers = Self.orderedIdentifiers(staged, entries: entries)
            index.listStats = stats
            index.compiledAt = Date()
            do {
                try index.save()
            } catch {
                return nil
            }
        }
        guard index.covers(entries.map(\.id)) else { return nil }
        return index
    }

    /// Compiles one list. A failed chunk removes only identifiers this attempt introduced.
    private func compileList(_ entry: FilterListEntry, previousIDs: Set<String>) async -> ListCompile {
        if Self.failNextListCompile.remove(entry.id) != nil {
            let message = "missing \(entry.id)"
            logger.error("\(message, privacy: .public)")
            FilterLog.log("browser-filters", message)
            return .failed(message)
        }
        guard let text = sourceText(entry.id) else {
            let message = "missing \(entry.id)"
            logger.error("\(message, privacy: .public)")
            FilterLog.log("browser-filters", message)
            return .failed(message)
        }
        let sourceRules = Self.countSourceRules(text)
        let chunks: [ConvertedChunk]
        do {
            chunks = try convertChunks(id: entry.id, text: text)
        } catch {
            let message = "convert \(entry.id): \(error.localizedDescription)"
            logger.error("\(message, privacy: .public)")
            FilterLog.log("browser-filters", message)
            return .failed(message)
        }
        if chunks.isEmpty {
            let message = "convert \(entry.id): empty"
            FilterLog.log("browser-filters", message)
            return .failed(message)
        }
        let blocks = chunks.reduce(0) { $0 + Self.countBlockActions($1.json) }
        if let rejection = rejectedProtection(entry: entry, blocks: blocks) {
            logger.error("\(rejection, privacy: .public)")
            FilterLog.log("browser-filters", rejection)
            return .rejected(rejection)
        }

        var newIDs: [String] = []
        var safariRules = 0
        for (offset, chunk) in chunks.filter({ $0.ruleCount > 0 }).enumerated() {
            let identifier = BrowserFilterStorage.contentRuleIdentifier(
                listID: entry.id,
                chunk: offset,
                source: chunk.source
            )
            safariRules += chunk.ruleCount
            do {
                // A retry may rebuild engines with identical list bytes. Keep an
                // already-resolvable chunk rather than recompiling its identifier.
                let reusable: Bool
                if previousIDs.contains(identifier) {
                    reusable = await ContentRuleListIO.lookUp(identifier: identifier) != nil
                } else {
                    reusable = false
                }
                if !reusable {
                    try await ContentRuleListIO.compile(identifier: identifier, json: chunk.json)
                }
                newIDs.append(identifier)
            } catch {
                let message = "compile \(entry.id) chunk \(offset): \(error.localizedDescription)"
                logger.error("\(message, privacy: .public)")
                FilterLog.log("browser-filters", message)
                await removeIntroduced(newIDs, keeping: previousIDs)
                return .failed(message)
            }
        }
        let introduced = newIDs.filter { !previousIDs.contains($0) }
        var stat = ListStat(sourceRules: sourceRules, safariRules: safariRules, groups: newIDs.count)
        stat.blockActions = blocks
        FilterLog.log(
            "browser-filters",
            "\(entry.id) source=\(sourceRules) safari=\(safariRules) groups=\(newIDs.count)"
        )
        return .compiled(ids: newIDs, stat: stat, introduced: introduced)
    }

    /// EasyList and EasyPrivacy must still block. A weak cached or previous generation is replaced with the bundled baseline.
    private func rejectedProtection(entry: FilterListEntry, blocks: Int) -> String? {
        guard Self.requiresBlockGate(entry.id) else { return nil }
        guard blockCountPasses(entry.id, blocks) else {
            let baselineText = baselineBlockCount(entry.id).map(String.init) ?? "missing"
            return "rejected \(entry.id) blocks=\(blocks) baseline=\(baselineText)"
        }
        return nil
    }

    private struct GuardResult {
        var safe: Bool
        var replaced: Bool
    }

    /// Required lists with a failing or missing recorded count take the bundled baseline.
    private func guardRequiredLists(
        _ staged: inout [String: [String]],
        stats: inout [String: ListStat],
        entries: [FilterListEntry]
    ) async -> GuardResult {
        var safe = true
        var replaced = false
        for entry in entries where Self.requiresBlockGate(entry.id) {
            if blockCountPasses(entry.id, stats[entry.id]?.blockActions), staged[entry.id]?.isEmpty == false {
                continue
            }
            let recorded = stats[entry.id]?.blockActions
            let recordedText = recorded.map(String.init) ?? "missing"
            let baselineText = baselineBlockCount(entry.id).map(String.init) ?? "missing"
            let message = "rejected \(entry.id) blocks=\(recordedText) baseline=\(baselineText)"
            logger.error("\(message, privacy: .public)")
            FilterLog.log("browser-filters", message)
            guard let baseline = await retainedBaselineIdentifier(entry.id),
                  let blocks = baselineBlockCount(entry.id) else {
                staged[entry.id] = []
                safe = false
                continue
            }
            if staged[entry.id] != [baseline] || stats[entry.id]?.blockActions != blocks {
                replaced = true
            }
            staged[entry.id] = [baseline]
            var stat = stats[entry.id] ?? ListStat(sourceRules: 0, safariRules: blocks, groups: 1)
            stat.safariRules = blocks
            stat.groups = 1
            stat.blockActions = blocks
            stats[entry.id] = stat
        }
        return GuardResult(safe: safe, replaced: replaced)
    }

    private func blockCountPasses(_ listID: String, _ blocks: Int?) -> Bool {
        guard Self.requiresBlockGate(listID) else { return true }
        guard let blocks, let baseline = baselineBlockCount(listID) else { return false }
        return blocks > 0 && blocks * 2 >= baseline
    }

    nonisolated private static func requiresBlockGate(_ listID: String) -> Bool {
        listID == "easylist" || listID == "easyprivacy"
    }

    private static func orderedIdentifiers(_ staged: [String: [String]], entries: [FilterListEntry]) -> [String] {
        var ids: [String] = []
        var seen = Set<String>()
        for entry in entries {
            for id in staged[entry.id] ?? [] where seen.insert(id).inserted {
                ids.append(id)
            }
        }
        for (listID, listIDs) in staged where !entries.contains(where: { $0.id == listID }) {
            for id in listIDs where seen.insert(id).inserted {
                ids.append(id)
            }
        }
        return ids
    }

    private func baselineBlockCount(_ listID: String) -> Int? {
        if let override = Self.blockFloorOverride?[listID] { return override }
        if let cached = baselineBlockCounts[listID] { return cached }
        guard let count = ProtectionGate.bundledBlockActionCount(name: listID) else { return nil }
        baselineBlockCounts[listID] = count
        return count
    }

    nonisolated static func countBlockActions(_ json: String) -> Int {
        guard let data = json.data(using: .utf8) else { return 0 }
        return countBlockActions(data)
    }

    nonisolated static func countBlockActions(_ data: Data) -> Int {
        guard let rules = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return 0 }
        return rules.reduce(0) { count, rule in
            let type = (rule["action"] as? [String: Any])?["type"] as? String
            return count + (type == "block" ? 1 : 0)
        }
    }

    /// Bundled EasyList or EasyPrivacy, when that cache id is already in the rule store.
    private func retainedBaselineIdentifier(_ listID: String) async -> String? {
        guard let identifier = ProtectionGate.installedBaselineIdentifier(name: listID) else { return nil }
        guard await ContentRuleListIO.lookUp(identifier: identifier) != nil else { return nil }
        return identifier
    }

    private func removeIntroduced(_ identifiers: [String], keeping previous: Set<String>) async {
        for identifier in identifiers where !previous.contains(identifier) {
            await ContentRuleListIO.remove(identifier: identifier)
        }
    }

    private func publishState(stats: [String: ListStat], compiledAt: Date?, error: String?) async {
        await MainActor.run {
            State.shared.listStats = stats
            if let compiledAt {
                State.shared.lastCompiled = compiledAt
            }
            State.shared.lastError = error
        }
    }

    nonisolated static func indexModificationDate() -> Date? {
        let path = BrowserFilterStorage.compiledIndexURL.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        return attrs[.modificationDate] as? Date
    }

    /// `source` is the list text this chunk was converted from. It keys the compiled rule list.
    private typealias ConvertedChunk = (json: String, ruleCount: Int, source: String)

    private func convertChunks(id: String, text: String) throws -> [ConvertedChunk] {
        guard let converted = ContentBlockerConverter.convert(listText: text) else {
            throw CompilerError.convertFailed(id)
        }
        if converted.ruleCount <= Self.safariRuleCap {
            return [(converted.json, converted.ruleCount, text)]
        }
        // A single unsplittable source rule must fail rather than recurse forever.
        guard text.split(whereSeparator: \.isNewline).count > 1 else {
            throw CompilerError.convertFailed(id)
        }
        let groups = max(2, (converted.ruleCount + Self.safariRuleCap - 1) / Self.safariRuleCap)
        var result: [ConvertedChunk] = []
        for piece in Self.splitSource(text, into: groups) {
            result.append(contentsOf: try convertChunks(id: id, text: piece))
        }
        return result
    }

    /// False when the engines were not written and published.
    private func serializeEngines(entries: [FilterListEntry]) async -> Bool {
        let standardEntries = entries.filter { $0.level != .aggressive }
        let hasAggressive = entries.contains { $0.level == .aggressive }
        guard let standard = await buildEngine(entries: standardEntries) else { return false }
        let aggressive: AdblockEngine
        if hasAggressive, let built = await buildEngine(entries: entries) {
            aggressive = built
        } else {
            aggressive = standard
        }
        do {
            var wroteStandard = false
            if let data = standard.serialized() {
                try data.write(to: BrowserFilterStorage.engineURL, options: .atomic)
                wroteStandard = true
            }
            if aggressive !== standard, let data = aggressive.serialized() {
                try data.write(to: BrowserFilterStorage.engineAggressiveURL, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: BrowserFilterStorage.engineAggressiveURL)
            }
            guard wroteStandard else { return false }
            await EngineStore.shared.replace(standard: standard, aggressive: aggressive)
            return true
        } catch {
            logger.error("engine write \(error.localizedDescription, privacy: .public)")
            FilterLog.log("browser-filters", "engine write \(error.localizedDescription)")
            return false
        }
    }

    private func buildEngine(entries: [FilterListEntry]) async -> AdblockEngine? {
        var parts: [AdblockEngine.List] = []
        parts.reserveCapacity(entries.count)
        for entry in entries {
            if let text = sourceText(entry.id) {
                parts.append(AdblockEngine.List(entry: entry, text: text))
            } else if Self.requiresBlockGate(entry.id) {
                let message = "engine serialize: unreadable \(entry.id)"
                logger.error("\(message, privacy: .public)")
                FilterLog.log("browser-filters", message)
                return nil
            }
        }
        guard parts.contains(where: { !$0.text.isEmpty }) else { return nil }
        let lists = parts
        let resources = AdblockResources.currentJSON()
        let built: AdblockEngine? = await Task.detached(priority: .utility) {
            guard let engine = AdblockEngine(lists: lists) else { return nil }
            if let resources {
                _ = engine.useResources(json: resources)
            }
            return engine
        }.value
        if built == nil {
            let message = "engine serialize failed"
            logger.error("\(message, privacy: .public)")
            FilterLog.log("browser-filters", message)
            await MainActor.run {
                if State.shared.lastError == nil {
                    State.shared.lastError = message
                }
            }
        }
        return built
    }

    nonisolated func sourceFingerprint(entries: [FilterListEntry]) -> String {
        var hash = SHA256()
        hash.update(data: Data(AdblockEngine.cacheVersion.utf8))
        hash.update(data: Data(ContentBlockerConverter.engineVersion.utf8))
        hash.update(data: Data([0]))
        for entry in entries {
            hash.update(data: Data([entry.scriptletPermissions]))
            hash.update(data: Data(entry.id.utf8))
            hash.update(data: Data([0]))
            if let text = sourceText(entry.id) {
                hash.update(data: Data(text.utf8))
            }
            hash.update(data: Data([0]))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func countSourceRules(_ text: String) -> Int {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("!") && !trimmed.hasPrefix("[")
        }.count
    }

    nonisolated static func splitSource(_ text: String, into groups: Int) -> [String] {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard groups > 1, !lines.isEmpty else { return [text] }
        let size = max(1, (lines.count + groups - 1) / groups)
        var chunks: [String] = []
        var start = 0
        while start < lines.count {
            let end = min(start + size, lines.count)
            chunks.append(lines[start..<end].joined(separator: "\n"))
            start = end
        }
        return chunks
    }

    /// Launch attaches `rain.mac.baseline.*` before the first load. Refresh must
    /// leave those cache ids in place so the next launch does not recompile them.
    private static func replacesOnRefresh(_ identifier: String) -> Bool {
        identifier.hasPrefix("rain.") && !identifier.hasPrefix("rain.mac.baseline.")
    }

    private enum CompilerError: LocalizedError {
        case convertFailed(String)
        var errorDescription: String? {
            switch self {
            case .convertFailed(let id): return "convert failed for \(id)"
            }
        }
    }
}
