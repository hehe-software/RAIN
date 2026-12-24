// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import CoreFoundation
import WebKit

/// The page the Shields handlers report into. One web view.
@MainActor
protocol ShieldReportPage: AnyObject {
    var isClosed: Bool { get }
    var recordsDiagnostics: Bool { get }
    var queryGate: ShieldQueryGate { get }
    func hello(_ h: DocumentHello, frame: WKFrameInfo, reply: @escaping (HelloReply?, String?) -> Void)
    func existingDocument(_ id: UInt) -> DocumentRecord?
    func main(of record: DocumentRecord) -> DocumentRecord?
    func noteBlockedQuery(url: URL, in main: DocumentRecord)
    func noteObservedBlockedLoad(url: URL, in main: DocumentRecord)
    func noteCosmeticHits(_ count: Int, in main: DocumentRecord)
    func noteCosmeticInjection(scriptlets: Int, record: DocumentRecord)
    func runPageScriptlet(_ source: String, scriptletCount: Int, frameKey: String, in frame: WKFrameInfo, record: DocumentRecord)
    func markEngineUnavailable()
    func diagnosticLine(_ text: String) -> String?
}

struct DocumentHello {
    var document: UInt?
    var owner: UInt?
    var restored: Bool
}

struct HelloReply {
    var document: UInt
    var owner: UInt
    var active: Bool
    var revision: UInt
}

/// Decimal strings avoid JavaScript integer precision loss. Fractional and Boolean ids are invalid.
private enum DocumentInput {
    static func uint(_ value: Any?) -> UInt? {
        if let text = value as? String {
            guard !text.isEmpty, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
            return UInt(text)
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let text = number.stringValue
        guard text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else { return nil }
        return UInt(text)
    }

    @MainActor static func record(_ message: WKScriptMessage, page: any ShieldReportPage) -> DocumentRecord? {
        guard !page.isClosed, message.world == BrowserScripts.shieldsWorld,
              message.webView === message.frameInfo.webView,
              let body = message.body as? [String: Any],
              let id = uint(body["document"]), let owner = uint(body["owner"]),
              let record = page.existingDocument(id), record.ownerID == owner,
              record.isMainFrame == message.frameInfo.isMainFrame else { return nil }
        return record
    }
}

@MainActor
final class DocumentHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var page: (any ShieldReportPage)?
    /// Awaited before registration; nil in production.
    static var didHideForTesting: (@MainActor (WKFrameInfo) async -> Void)?
    static var beforeHello: (@MainActor (DocumentHello) async -> Void)?

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let page, !page.isClosed, message.world == BrowserScripts.shieldsWorld,
              message.webView === message.frameInfo.webView,
              let body = message.body as? [String: Any] else { replyHandler(nil, "invalid"); return }
        if body["event"] as? String == "hide" {
            if let check = Self.didHideForTesting { Task { @MainActor in await check(message.frameInfo) } }
            guard let record = DocumentInput.record(message, page: page) else { replyHandler(nil, "unknown"); return }
            record.isActive = false
            page.queryGate.cancel(document: record.documentID)
            if body["persisted"] as? Bool == false, let main = page.main(of: record) {
                main.subframeScriptletFrames.removeValue(forKey: record.documentID)
            }
            replyHandler(true, nil)
            return
        }
        guard body["event"] as? String == "hello", let restored = body["restored"] as? Bool else {
            replyHandler(nil, "invalid"); return
        }
        let document = DocumentInput.uint(body["document"])
        let owner = DocumentInput.uint(body["owner"])
        guard (body["document"] == nil || document != nil),
              (body["owner"] == nil || owner != nil) else { replyHandler(nil, "invalid"); return }
        let hello = DocumentHello(document: document, owner: owner, restored: restored)
        Task { @MainActor in
            if let pause = Self.beforeHello { await pause(hello) }
            guard !page.isClosed else { replyHandler(nil, "closed"); return }
            page.hello(hello, frame: message.frameInfo) { value, error in
                guard let value else { replyHandler(nil, error); return }
                replyHandler(["document": String(value.document), "owner": String(value.owner),
                              "active": value.active, "revision": value.revision], nil)
            }
        }
    }
}

/// Shields bridges, plus the media detection handlers.
@MainActor
final class BrowserMessageHandlers {
    let gate = ShieldQueryGate()
    let cosmetic = CosmeticReplyHandler()
    let classIds = ClassIdsReplyHandler()
    let request = RequestHandler()
    let stats = StatsHandler()
    let document = DocumentHandler()
    let detect = MediaDetectHandler()
    let media = MediaEventHandler()
    let sidebar = SidebarMediaHandler()

    weak var page: (any ShieldReportPage)? {
        didSet {
            cosmetic.page = page
            classIds.page = page
            request.page = page
            stats.page = page
            document.page = page
        }
    }

    weak var mediaPage: (any MediaReportPage)? {
        didSet {
            detect.page = mediaPage
            media.page = mediaPage
            sidebar.page = mediaPage
        }
    }

    var onDetectedMedia: ((DetectedMedia) -> Void)? {
        didSet { detect.onAdmitted = onDetectedMedia }
    }

    init() {
        cosmetic.gate = gate
        classIds.gate = gate
        request.gate = gate
    }
}

@MainActor
final class CosmeticReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var page: (any ShieldReportPage)?
    var gate: ShieldQueryGate?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let page, !page.isClosed else { replyHandler(nil, "closed"); return }
        guard let record = DocumentInput.record(message, page: page),
              let main = page.main(of: record) else { replyHandler(nil, "unknown"); return }
        guard main.isBlockingEnabled else {
            replyHandler(CosmeticPayload.empty.jsonObject(), nil)
            return
        }
        guard let frameURL = FrameIdentity.sourceURL(message.frameInfo, main: main.url) else {
            replyHandler(nil, "unready")
            return
        }
        guard let engine = EngineStore.shared.engine(for: main.shields.adsLevel) else {
            page.markEngineUnavailable()
            replyHandler(nil, "unready")
            return
        }
        let revision = main.revision
        let key = Self.cacheKey(frameURL, main: main, engine: engine)
        let documentToken = Self.documentToken(message.body)
        if let cached = page.queryGate.cached(key) {
            replyCosmetic(
                cached,
                frame: message.frameInfo,
                documentToken: documentToken,
                record: record,
                replyHandler: replyHandler
            )
            return
        }
        let hideFirstParty = main.shields.adsLevel == .aggressive
        let frame = message.frameInfo
        let token = documentToken
        let fingerprinting = main.shields.fingerprinting.rawValue
        let cookies = main.shields.cookies.rawValue
        let host = main.shields.host
        let admission = page.queryGate
        let admissionGeneration = admission.generation
        Task { @MainActor [weak page] in
            // This is a one-shot post from cosmetic.js: an empty busy reply
            // permanently loses this frame's payload and page-world scriptlets.
            // Registration may release several frames together; wait for a slot
            // just as navigation payload construction does.
            guard record.isActive, page.map({ !$0.isClosed && $0.existingDocument(record.documentID) === record }) == true else {
                replyHandler(nil, "unready"); return
            }
            guard await admission.acquire(document: record.documentID, generation: admissionGeneration) else {
                replyHandler(nil, "unready")
                return
            }
            guard record.isActive, page.map({ !$0.isClosed && $0.existingDocument(record.documentID) === record
                && $0.main(of: record) === main && main.revision == revision }) == true else {
                admission.end(); replyHandler(nil, "stale"); return
            }
            let built = await ShieldQueryGate.offMain {
                CosmeticPayload.buildIfAvailable(for: frameURL, engine: engine, hideFirstPartyContent: hideFirstParty)
            }
            await MainActor.run {
                admission.end()
                guard let page, !page.isClosed, record.isActive, page.existingDocument(record.documentID) === record,
                      page.main(of: record) === main, main.revision == revision else {
                    replyHandler(nil, "stale")
                    return
                }
                guard var payload = built else {
                    page.markEngineUnavailable()
                    replyHandler(nil, "unready")
                    return
                }
                payload.fingerprinting = fingerprinting
                payload.cookies = cookies
                payload.farbling = FarblingSession.args(for: host)
                page.queryGate.store(payload, for: key, available: true)
                replyCosmetic(payload, frame: frame, documentToken: token, record: record, replyHandler: replyHandler)
            }
        }
    }

    /// CSS stays in the isolated world. Scriptlets that patch page APIs run in the page world.
    /// The execution key is this frame plus its document id, so the same URL does not collapse two documents.
    private func replyCosmetic(
        _ payload: CosmeticPayload,
        frame: WKFrameInfo,
        documentToken: String?,
        record: DocumentRecord,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        var visible = payload.forFrame(isMainFrame: frame.isMainFrame)
        if let line = page?.diagnosticLine(
            "document=\(record.documentID) cosmetic reply selectors=\(visible.hideSelectors.count) url=\(record.url.absoluteString)"
        ) {
            FilterLog.log("browser-cosmetic", line)
        }
        let script = visible.injectedScript
        let scriptlets = visible.scriptletCount
        visible.injectedScript = ""
        replyHandler(visible.jsonObject(), nil)
        guard !frame.isMainFrame, !script.isEmpty, let page, !page.isClosed else { return }
        let frameKey = FrameDocumentKey.scriptlet(frame, token: documentToken)
        let count = scriptlets > 0 ? scriptlets : 1
        page.runPageScriptlet(script, scriptletCount: count, frameKey: frameKey, in: frame, record: record)
    }

    private static func documentToken(_ body: Any) -> String? {
        (body as? [String: Any])?["frameDocument"] as? String
    }

    private static func cacheKey(_ url: URL, main: DocumentRecord, engine: AdblockEngine) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return "\(components?.string ?? url.absoluteString)\n\(main.shields.adsLevel)\n\(ObjectIdentifier(engine))"
    }
}

@MainActor
final class ClassIdsReplyHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var page: (any ShieldReportPage)?
    var gate: ShieldQueryGate?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        let empty = ["standardSelectors": [String](), "aggressiveSelectors": [String]()]
        guard let page, let record = DocumentInput.record(message, page: page),
              let main = page.main(of: record), main.isBlockingEnabled,
              let frameURL = FrameIdentity.sourceURL(message.frameInfo, main: main.url) else {
            replyHandler(empty, nil)
            return
        }
        let body = message.body as? [String: Any] ?? [:]
        let classes = ShieldInput.bound(Self.strings(body["classes"]))
        let ids = ShieldInput.bound(Self.strings(body["ids"]))
        guard main.isBlockingEnabled else {
            replyHandler(empty, nil)
            return
        }
        guard let engine = EngineStore.shared.engine(for: main.shields.adsLevel) else {
            page.markEngineUnavailable()
            replyHandler(empty, nil)
            return
        }
        guard page.queryGate.tryBegin() else {
            replyHandler(empty, nil)
            return
        }
        let hideFirstParty = main.shields.adsLevel == .aggressive
        let revision = main.revision
        let key = Self.cacheKey(frameURL, main: main, engine: engine)
        let knownExceptions = page.queryGate.cached(key)?.exceptions
        Task {
            let selectors = await ShieldQueryGate.offMain {
                let exceptions = knownExceptions ?? CosmeticPayload.build(
                    for: frameURL,
                    engine: engine,
                    hideFirstPartyContent: hideFirstParty
                ).exceptions
                return engine.hiddenClassIdSelectors(classes: classes, ids: ids, exceptions: exceptions)
            }
            await MainActor.run {
                page.queryGate.end()
                guard !page.isClosed, page.existingDocument(record.documentID) === record,
                      page.main(of: record) === main, main.revision == revision else {
                    replyHandler(empty, nil)
                    return
                }
                let capped = ShieldInput.boundSelectors(selectors)
                let result: [String: [String]]
                if hideFirstParty {
                    result = ["standardSelectors": [], "aggressiveSelectors": capped]
                } else {
                    result = ["standardSelectors": capped, "aggressiveSelectors": []]
                }
                replyHandler(result, nil)
            }
        }
    }

    private static func cacheKey(_ url: URL, main: DocumentRecord, engine: AdblockEngine) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return "\(components?.string ?? url.absoluteString)\n\(main.shields.adsLevel)\n\(ObjectIdentifier(engine))"
    }

    private static func strings(_ value: Any?) -> [String] {
        if let values = value as? [String] { return values }
        if let values = value as? [Any] { return values.compactMap { $0 as? String } }
        return []
    }
}

@MainActor
private final class PendingRequest {
    let documentID: UInt
    let ownerID: UInt
    let id: String
    let resourceURL: URL
    let sourceURL: URL
    let type: RequestType
    let observed: Bool
    let reply: (Any?, String?) -> Void
    var expiry: Task<Void, Never>?
    var settled = false

    init(documentID: UInt, ownerID: UInt, id: String, resourceURL: URL, sourceURL: URL,
         type: RequestType, observed: Bool, reply: @escaping (Any?, String?) -> Void) {
        self.documentID = documentID; self.ownerID = ownerID; self.id = id
        self.resourceURL = resourceURL; self.sourceURL = sourceURL
        self.type = type; self.observed = observed; self.reply = reply
    }
    func settle(_ value: Any?, _ error: String?) {
        guard !settled else { return }
        settled = true; expiry?.cancel(); expiry = nil
        reply(value, error)
    }
}

@MainActor
final class RequestHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var page: (any ShieldReportPage)?
    var gate: ShieldQueryGate?
    /// Awaited after the engine query and before recording. Nil in production.
    static var afterEngineQuery: (@MainActor () async -> Void)?
    /// Observes an actual engine query, including its URL; nil in production.
    static var didQueryEngineForTesting: (@MainActor (URL) -> Void)?
    private var pendingWhenUnready: [PendingRequest] = []
    var parkedCount: Int { pendingWhenUnready.count }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard let page, !page.isClosed else { replyHandler(nil, "closed"); return }
        guard message.world == BrowserScripts.shieldsWorld,
              message.webView === message.frameInfo.webView,
              let body = message.body as? [String: Any],
              let document = DocumentInput.uint(body["document"]),
              let owner = DocumentInput.uint(body["owner"]),
              let id = body["id"] as? String, !id.isEmpty, id.count <= 32,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }),
              let text = body["resourceURL"] as? String, let resource = ShieldInput.url(text),
              let scheme = resource.scheme?.lowercased(),
              !["data", "blob", "about", "javascript"].contains(scheme),
              let rawType = body["resourceType"] as? String,
              ["xmlhttprequest", "websocket", "ping", "script", "image", "stylesheet", "font", "media", "sub_frame", "object"].contains(rawType),
              let observed = body["observed"] as? Bool else { replyHandler(nil, "invalid"); return }
        guard let record = page.existingDocument(document) else { replyHandler(nil, "unknown"); return }
        guard record.ownerID == owner, record.isMainFrame == message.frameInfo.isMainFrame,
              let main = page.main(of: record) else { replyHandler(nil, "invalid"); return }
        guard let source = FrameIdentity.sourceURL(message.frameInfo, main: main.url) else {
            replyHandler(nil, "invalid")
            return
        }
        let item = PendingRequest(documentID: document, ownerID: owner, id: id, resourceURL: resource,
                                  sourceURL: source, type: Self.requestType(from: rawType), observed: observed, reply: replyHandler)
        decide(item)
    }

    private func decide(_ item: PendingRequest) {
        guard !item.settled else { return }
        guard let page, !page.isClosed else { item.settle(nil, "closed"); return }
        guard let record = page.existingDocument(item.documentID),
              let main = page.main(of: record), main.documentID == item.ownerID else { item.settle(nil, "unknown"); return }
        guard main.isBlockingEnabled else { item.settle(false, nil); return }
        guard let engine = EngineStore.shared.engine(for: main.shields.adsLevel) else {
            page.markEngineUnavailable()
            guard pendingWhenUnready.count < ShieldInput.maxOutstanding else { item.settle(nil, "unready"); return }
            pendingWhenUnready.append(item)
            item.expiry = Task { @MainActor [weak self, weak item] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, let item, !item.settled else { return }
                self.pendingWhenUnready.removeAll { $0 === item }
                item.settle(nil, "unready")
            }
            return
        }
        run(item, record: record, main: main, engine: engine)
    }

    func resumeUnready() {
        let queued = pendingWhenUnready
        pendingWhenUnready.removeAll()
        for item in queued {
            item.expiry?.cancel(); item.expiry = nil
            decide(item)
        }
    }

    func failPending(_ error: String) {
        let queued = pendingWhenUnready; pendingWhenUnready.removeAll()
        for item in queued { item.settle(nil, error) }
    }

    private func run(_ item: PendingRequest, record: DocumentRecord, main: DocumentRecord, engine: AdblockEngine) {
        guard let page, !page.isClosed else { item.settle(nil, "closed"); return }
        guard page.queryGate.tryBegin() else { item.settle(nil, "busy"); return }
        let revision = main.revision
        Task { @MainActor in
            let blocked = await ShieldQueryGate.offMain {
                engine.shouldBlock(url: item.resourceURL, sourceURL: item.sourceURL, type: item.type)
            }
            Self.didQueryEngineForTesting?(item.resourceURL)
            if let pause = Self.afterEngineQuery { await pause() }
            page.queryGate.end()
            guard !page.isClosed else { item.settle(nil, "closed"); return }
            guard page.existingDocument(item.documentID) === record, page.main(of: record) === main,
                  main.revision == revision else { item.settle(nil, "stale"); return }
            if blocked {
                if item.observed { page.noteObservedBlockedLoad(url: item.resourceURL, in: main) }
                else { page.noteBlockedQuery(url: item.resourceURL, in: main) }
            }
            item.settle(item.observed ? false : blocked, nil)
        }
    }

    private static func requestType(from raw: String) -> RequestType {
        switch raw {
        case "xmlhttprequest", "xhr", "fetch":
            return .xmlhttprequest
        case "websocket":
            return .websocket
        case "script":
            return .script
        case "image":
            return .image
        case "stylesheet":
            return .stylesheet
        case "font":
            return .font
        case "media":
            return .media
        case "sub_frame", "subdocument":
            return .subFrame
        case "document", "main_frame":
            return .document
        case "object", "embed":
            return .object
        case "ping", "beacon":
            return .xmlhttprequest
        default:
            return RequestType(rawValue: raw) ?? .other
        }
    }

}

@MainActor
final class StatsHandler: NSObject, WKScriptMessageHandler {
    weak var page: (any ShieldReportPage)?
    #if DEBUG
    private var didLogFirstMatchedElement = false
    #endif

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let page, let record = DocumentInput.record(message, page: page),
              let main = page.main(of: record), main.isBlockingEnabled,
              let body = message.body as? [String: Any] else { return }
        if body["kind"] as? String == "cosmetic" {
            let injected = Self.boundedInt(body["injectedBytes"])
            let scriptlets = Self.boundedInt(body["scriptlets"])
            let error = (body["error"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? "none"
            if let line = page.diagnosticLine("injected=\(injected) scriptlets=\(scriptlets) error=\(error)") {
                FilterLog.log("browser-cosmetic", line)
            }
            page.noteCosmeticInjection(scriptlets: scriptlets, record: record)
            #if DEBUG
            if message.frameInfo.isMainFrame {
                didLogFirstMatchedElement = false
            }
            #endif
            return
        }
        guard let hits = ShieldArithmetic.acceptedDelta(Self.intValue(body["hits"])) else { return }
        #if DEBUG
        if message.frameInfo.isMainFrame {
            logMatchedSelectors(body)
        }
        #endif
        page.noteCosmeticHits(hits, in: main)
    }

    #if DEBUG
    private func logMatchedSelectors(_ body: [String: Any]) {
        let matched = (body["matched"] as? [String])
            ?? (body["matched"] as? [Any])?.compactMap { $0 as? String }
            ?? []
        guard !matched.isEmpty else { return }
        for selector in matched.prefix(60) {
            let clipped = String(selector.prefix(ShieldInput.maxItemLength))
            if let line = page?.diagnosticLine(clipped) {
                FilterLog.log("browser-cosmetic-hit", line)
            }
        }
        guard !didLogFirstMatchedElement else { return }
        guard let sent = body["first"] as? String, !sent.isEmpty else { return }
        didLogFirstMatchedElement = true
        if let line = page?.diagnosticLine(String(sent.prefix(120))) {
            FilterLog.log("browser-cosmetic-hit", line)
        }
    }
    #endif

    private static func intValue(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let number = value as? NSNumber { return number.intValue }
        return 0
    }

    /// Scriptlet metadata is diagnostic. A forged giant count is not stored.
    private static func boundedInt(_ value: Any?) -> Int {
        let number = intValue(value)
        guard number >= 0, number <= ShieldArithmetic.maxDelta else { return 0 }
        return number
    }
}
