// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

/// Bounds for untrusted page messages. Out-of-range numbers are dropped, not clamped into a count.
enum ShieldArithmetic {
    static let maxDelta = 10_000

    static func acceptedDelta(_ value: Int) -> Int? {
        guard value > 0, value <= maxDelta else { return nil }
        return value
    }

    static func saturatingAdd(_ lhs: Int, _ rhs: Int) -> Int {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return sum }
        return rhs < 0 ? Int.min : Int.max
    }
}

enum ShieldInput {
    static let maxItems = 200
    static let maxItemLength = 128
    /// Class and id selectors are CSS, so the reply cap is wider than a class-name token.
    static let maxSelectorLength = 512
    static let maxOutstanding = 8
    static let cacheCapacity = 32
    static let maxURLLength = 4_096

    static func bound(_ values: [String]) -> [String] {
        values.prefix(maxItems).map { String($0.prefix(maxItemLength)) }
    }

    static func boundSelectors(_ values: [String]) -> [String] {
        values.prefix(maxItems).map { String($0.prefix(maxSelectorLength)) }
    }

    static func url(_ string: String) -> URL? {
        guard string.count <= maxURLLength, let url = URL(string: string) else { return nil }
        return url
    }
}

/// Persistence is bounded by 2,500 × (N + T), T ≤ N: at most 5,000N.
/// Allowances and the issuance clock survive web-content process termination.
final class SpentAllowance {
    var queries = 0
    var cosmetic = 0
}

final class DocumentRecord {
    static let persistedQueryCap = 500
    static var persistedCosmeticCap = 2_000
    let documentID: UInt
    let epoch: UInt
    let isMainFrame: Bool
    let ownerID: UInt
    var url: URL
    var shields: SiteShieldSettings
    var isBlockingEnabled: Bool
    var revision: UInt = 0
    var isActive = true
    var blockedQueryCount = 0
    var cosmeticHits = 0
    var mainFrameScriptlets = 0
    var subframeScriptlets = 0
    var subframeScriptletFrames: [UInt: String] = [:]
    var childIDs: [UInt] = []
    let countedQueryURLs = ObservedLoadSet(capacity: persistedQueryCap)
    let blockedLoadURLs = ObservedLoadSet()
    let spent: SpentAllowance

    init(documentID: UInt, epoch: UInt, ownerID: UInt, isMainFrame: Bool,
         url: URL, shields: SiteShieldSettings, spent: SpentAllowance) {
        self.documentID = documentID
        self.epoch = epoch
        self.ownerID = ownerID
        self.isMainFrame = isMainFrame
        self.url = url
        self.shields = shields
        self.isBlockingEnabled = shields.shieldsEnabled
        self.spent = spent
    }

    /// Returns the portion admitted to the persistent estimate.
    func recordBlockedQuery(_ url: URL, persists: Bool) -> Int {
        guard countedQueryURLs.insert(url.absoluteString) else { return 0 }
        blockedQueryCount = ShieldArithmetic.saturatingAdd(blockedQueryCount, 1)
        guard persists, spent.queries < Self.persistedQueryCap else { return 0 }
        spent.queries = ShieldArithmetic.saturatingAdd(spent.queries, 1)
        return 1
    }

    /// Page counts keep growing after the lifetime persistence allowance is exhausted.
    func recordCosmeticHits(_ count: Int, persists: Bool) -> Int {
        guard let count = ShieldArithmetic.acceptedDelta(count) else { return 0 }
        cosmeticHits = ShieldArithmetic.saturatingAdd(cosmeticHits, count)
        guard persists else { return 0 }
        let portion = min(count, max(0, Self.persistedCosmeticCap - spent.cosmetic))
        spent.cosmetic = ShieldArithmetic.saturatingAdd(spent.cosmetic, portion)
        return portion
    }

}

struct DocumentRegistry {
    static var mainCap = 16
    static var childCap = 128
    private(set) var currentMain: UInt?
    private var issued: UInt = 0
    private var records: [UInt: DocumentRecord] = [:]
    private var mains: [UInt] = []
    private var spentAllowances: [UInt: SpentAllowance] = [:]

    mutating func mint() -> (epoch: UInt, documentID: UInt) {
        precondition(issued < UInt.max, "Document identity exhausted")
        issued += 1
        return (issued, issued)
    }

    func wasIssued(_ id: UInt) -> Bool { id > 0 && id <= issued }
    func record(_ id: UInt) -> DocumentRecord? { records[id] }

    mutating func allowance(for mainID: UInt) -> SpentAllowance {
        if let spent = spentAllowances[mainID] { return spent }
        let spent = SpentAllowance()
        spentAllowances[mainID] = spent
        return spent
    }

    mutating func adopt(main: DocumentRecord) {
        records[main.documentID] = main
        currentMain = main.documentID
        mains.removeAll { $0 == main.documentID }
        mains.append(main.documentID)
        while mains.count > max(1, Self.mainCap) {
            let id = mains.removeFirst()
            if let old = records.removeValue(forKey: id) {
                for child in old.childIDs { records.removeValue(forKey: child) }
                old.subframeScriptletFrames.removeAll()
            }
        }
    }

    mutating func add(child: DocumentRecord) {
        guard let owner = records[child.ownerID], owner.isMainFrame else { return }
        records[child.documentID] = child
        owner.childIDs.append(child.documentID)
        while owner.childIDs.count > max(0, Self.childCap) {
            let id = owner.childIDs.removeFirst()
            records.removeValue(forKey: id)
            owner.subframeScriptletFrames.removeValue(forKey: id)
        }
    }

    func main(of record: DocumentRecord) -> DocumentRecord? {
        guard records[record.documentID] === record,
              let main = records[record.ownerID], main.isMainFrame else { return nil }
        return main
    }

    mutating func removeRecords(keepingCurrent: Bool = false) {
        let retained = keepingCurrent ? currentMain.flatMap { records[$0] } : nil
        records.removeAll()
        mains.removeAll()
        currentMain = nil
        if let retained {
            // The current (non-evictable) record keeps the crashed page's display.
            // Invalidate pre-termination work and drop all child registrations.
            retained.revision += 1
            retained.childIDs.removeAll()
            retained.subframeScriptletFrames.removeAll()
            adopt(main: retained)
        }
    }

    mutating func removeAll() {
        removeRecords()
        spentAllowances.removeAll()
        issued = 0
    }
}

/// Fragment shortcuts apply to same-document navigations only.
enum DocumentNavigation {
    static func isFragmentEligible(_ type: WKNavigationType, method: String?) -> Bool {
        let verb = (method ?? "GET").uppercased()
        if verb != "GET" && verb != "HEAD" { return false }
        switch type {
        case .linkActivated, .backForward, .other:
            return true
        case .formSubmitted, .formResubmitted, .reload:
            return false
        @unknown default:
            return false
        }
    }
}

/// Page-world program for a scriptlet body. `new Function` accepts the top-level `return` these bodies use.
enum PageScriptlet {
    static func program(_ source: String) -> String {
        let encoded: String
        if let data = try? JSONEncoder().encode(source),
           let text = String(data: data, encoding: .utf8) {
            encoded = text
        } else {
            encoded = "\"\""
        }
        return "(function(){try{(new Function(" + encoded + "))()}catch(e){}})()"
    }
}

/// Private pages produce no diagnostic line. Tests assert this value, not a log capture.
struct ShieldLogDecision: Equatable {
    var isPrivate: Bool

    func line(_ text: String) -> String? {
        isPrivate ? nil : text
    }
}

/// The frame WebKit reports. The message body does not choose the URL or the origin.
enum FrameIdentity {
    static func origin(scheme: String?, host: String?, port: Int?) -> String {
        guard let scheme = scheme?.lowercased(),
              let host = host?.lowercased(),
              !host.isEmpty,
              scheme == "http" || scheme == "https"
        else { return "" }
        let port = port ?? 0
        let isDefault = port == 0 || (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
        if isDefault { return "\(scheme)://\(host)" }
        return "\(scheme)://\(host):\(port)"
    }

    static func origin(of url: URL) -> String {
        origin(scheme: url.scheme, host: url.host, port: url.port)
    }

    static func origin(of origin: WKSecurityOrigin) -> String {
        self.origin(scheme: origin.`protocol`, host: origin.host, port: origin.port)
    }

    static func matches(_ frame: WKFrameInfo, documentURL: URL?) -> Bool {
        guard let documentURL else { return false }
        let frameOrigin = origin(of: frame.securityOrigin)
        let documentOrigin = origin(of: documentURL)
        return !frameOrigin.isEmpty && frameOrigin == documentOrigin
    }

    /// URL of the frame that sent the message. A body field is never the source.
    static func frameURL(_ frame: WKFrameInfo) -> URL? {
        if let url = frame.request.url, !origin(of: url).isEmpty {
            return url
        }
        let text = origin(of: frame.securityOrigin)
        guard !text.isEmpty else { return nil }
        return URL(string: text + "/")
    }

    /// The address Shields rules are looked up for. A sandboxed `about:` frame (`srcdoc`,
    /// `about:blank`) has no address and no origin of its own; its content comes from the page,
    /// so it takes the main document's. (Under a cross-site frame that reads as the page's site
    /// instead of the frame's; a sandboxed frame doesn't say who its parent is.)
    static func sourceURL(_ frame: WKFrameInfo, main: URL) -> URL? {
        if let url = frameURL(frame) { return url }
        guard !frame.isMainFrame, frame.request.url?.scheme?.lowercased() == "about" else { return nil }
        return main
    }
}

/// Distinct blocked resource URLs for one document. The same object can sit in a
/// protection snapshot, so recording another URL does not copy the set.
final class ObservedLoadSet {
    /// Matches `OBSERVED_CAP` in `requestBlocking.js`.
    static let cap = 400
    private var urls: Set<String> = []
    private let capacity: Int

    init(capacity: Int = ObservedLoadSet.cap) { self.capacity = capacity }

    var count: Int { urls.count }

    @discardableResult
    func insert(_ url: String) -> Bool {
        guard url.count <= ShieldInput.maxURLLength else { return false }
        guard urls.count < capacity else { return false }
        return urls.insert(url).inserted
    }
}

/// One scriptlet run for one frame document. The token is minted in that document.
enum FrameDocumentKey {
    static func scriptlet(_ frame: WKFrameInfo, token: String?) -> String {
        let origin = FrameIdentity.origin(of: frame.securityOrigin)
        let document = acceptedToken(token) ?? UUID().uuidString
        let place = frame.isMainFrame ? "main" : "child"
        return "\(place)\n\(origin)\n\(document)"
    }

    static func acceptedToken(_ token: String?) -> String? {
        guard let token, token.count >= 8, token.count <= 64,
              token.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) })
        else { return nil }
        return token
    }
}

/// Caps engine work and cosmetic replies for one tab.
@MainActor
final class ShieldQueryGate {
    private(set) var outstanding = 0
    private var order: [String] = []
    private var cache: [String: CosmeticPayload] = [:]
    private struct Waiter {
        let id: UUID
        let document: UInt?
        let continuation: CheckedContinuation<Bool, Never>
        let timer: Task<Void, Never>
    }
    private var waiters: [Waiter] = []
    private var accepting = true
    private(set) var generation: UInt = 0

    var cacheCount: Int { cache.count }

    func tryBegin() -> Bool {
        guard accepting, outstanding < ShieldInput.maxOutstanding else { return false }
        outstanding += 1
        return true
    }

    /// Bounded FIFO admission. Slots are reserved before waking a waiter.
    /// Refusal, expiry and lifecycle cancellation all return false.
    func acquire(document: UInt? = nil, generation expected: UInt? = nil) async -> Bool {
        guard accepting, expected == nil || expected == generation else { return false }
        if tryBegin() { return true }
        guard waiters.count < 64 else { return false }
        return await withCheckedContinuation { continuation in
            let id = UUID()
            let timer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                self?.removeWaiters { $0.id == id }
            }
            waiters.append(Waiter(id: id, document: document, continuation: continuation, timer: timer))
        }
    }

    func end() {
        outstanding = max(0, outstanding - 1)
        guard accepting, !waiters.isEmpty, outstanding < ShieldInput.maxOutstanding else { return }
        let waiter = waiters.removeFirst()
        waiter.timer.cancel()
        outstanding += 1
        waiter.continuation.resume(returning: true)
    }

    func invalidateWaits() {
        generation &+= 1
        removeWaiters { _ in true }
    }
    func cancel(document: UInt) { removeWaiters { $0.document == document } }
    func retainDocuments(_ exists: (UInt) -> Bool) {
        removeWaiters { $0.document.map { !exists($0) } ?? false }
    }

    func cancelWaits() {
        accepting = false
        invalidateWaits()
    }

    private func removeWaiters(where shouldRemove: (Waiter) -> Bool) {
        let removed = waiters.filter(shouldRemove)
        waiters.removeAll(where: shouldRemove)
        for waiter in removed {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: false)
        }
    }

    func cached(_ key: String) -> CosmeticPayload? {
        guard let value = cache[key] else { return nil }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
        return value
    }

    /// `available` is false when the engine could not answer. That result is not stored.
    func store(_ payload: CosmeticPayload, for key: String, available: Bool) {
        guard available else { return }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        } else if order.count >= ShieldInput.cacheCapacity, let oldest = order.first {
            order.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        order.append(key)
        cache[key] = payload
    }

    static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .userInitiated, operation: work).value
    }
}
