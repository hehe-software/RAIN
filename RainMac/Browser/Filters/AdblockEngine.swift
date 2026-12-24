// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import RainAdblockFFI

enum RequestType: String {
    case script
    case image
    case stylesheet
    case xmlhttprequest
    case fetch
    case font
    case media
    case websocket
    case subFrame = "sub_frame"
    case document
    case object
    case other
}

nonisolated struct CosmeticResources: Decodable {
    var hideSelectors: [String]
    var proceduralActions: [String]
    var exceptions: [String]
    var injectedScript: String
    var genericHide: Bool

    enum CodingKeys: String, CodingKey {
        case hideSelectors = "hide_selectors"
        case proceduralActions = "procedural_actions"
        case exceptions
        case injectedScript = "injected_script"
        case genericHide = "generichide"
    }
}

/// Owns a single-thread adblock-rust engine. Public methods take an internal lock.
nonisolated final class AdblockEngine: @unchecked Sendable {
    private let engine: OpaquePointer
    private let lock = NSLock()

    /// Cache envelope rejects engines built before per-list trust enforcement.
    static let cacheVersion = "rain-scriptlet-permissions-v1"
    private static let cacheHeader = Data((cacheVersion + "\n").utf8)

    struct List: Sendable {
        let entry: FilterListEntry
        let text: String
    }

    init?(lists: [List]) {
        // Explicitly owned buffers remain alive until Rust has parsed all lists.
        let buffers = lists.map { Array($0.text.utf8CString) }
        let pointers = buffers.map { bytes in
            let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count)
            bytes.withUnsafeBufferPointer { pointer.initialize(from: $0.baseAddress!, count: $0.count) }
            return pointer
        }
        defer { for pointer in pointers { pointer.deallocate() } }
        let texts = pointers.map { Optional(UnsafePointer($0)) }
        let lengths = lists.map { $0.text.utf8.count }
        let masks = lists.map { $0.entry.scriptletPermissions }
        let ptr = texts.withUnsafeBufferPointer { texts in
            lengths.withUnsafeBufferPointer { lengths in
                masks.withUnsafeBufferPointer { masks in
                    rain_engine_create_lists(texts.baseAddress, lengths.baseAddress, masks.baseAddress, lists.count)
                }
            }
        }
        guard let ptr else { return nil }
        engine = ptr
    }

    init?(rules: String) {
        let ptr = rules.withCString { rain_engine_create($0, rules.utf8.count) }
        guard let ptr else { return nil }
        engine = ptr
    }

    init?(serialized: Data) {
        guard serialized.starts(with: Self.cacheHeader) else { return nil }
        let payload = serialized.dropFirst(Self.cacheHeader.count)
        let ptr = payload.withUnsafeBytes { raw -> OpaquePointer? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return rain_engine_deserialize(base, raw.count)
        }
        guard let ptr else { return nil }
        engine = ptr
    }

    deinit {
        lock.lock()
        rain_engine_destroy(engine)
        lock.unlock()
    }

    func serialized() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        var len = 0
        guard let ptr = rain_engine_serialize(engine, &len) else { return nil }
        defer { rain_adblock_free_bytes(ptr, len) }
        var data = Self.cacheHeader
        data.append(Data(bytes: ptr, count: len))
        return data
    }

    func useResources(json: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return json.withCString { rain_engine_use_resources_json(engine, $0, json.utf8.count) }
    }

    func cosmeticResources(for url: URL) -> CosmeticResources? {
        lock.lock()
        defer { lock.unlock() }
        let s = url.absoluteString
        guard let ptr = s.withCString({ rain_engine_url_cosmetic_resources(engine, $0, s.utf8.count) }) else {
            return nil
        }
        defer { rain_adblock_free_string(ptr) }
        return try? JSONDecoder().decode(CosmeticResources.self, from: Data(String(cString: ptr).utf8))
    }

    func hiddenClassIdSelectors(classes: [String], ids: [String], exceptions: [String]) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard
            let classesJSON = encodeJSONArray(classes),
            let idsJSON = encodeJSONArray(ids),
            let exceptionsJSON = encodeJSONArray(exceptions)
        else {
            return []
        }
        let ptr = classesJSON.withCString { classesPtr in
            idsJSON.withCString { idsPtr in
                exceptionsJSON.withCString { exceptionsPtr in
                    rain_engine_hidden_class_id_selectors(
                        engine,
                        classesPtr, classesJSON.utf8.count,
                        idsPtr, idsJSON.utf8.count,
                        exceptionsPtr, exceptionsJSON.utf8.count
                    )
                }
            }
        }
        guard let ptr else { return [] }
        defer { rain_adblock_free_string(ptr) }
        return (try? JSONDecoder().decode([String].self, from: Data(String(cString: ptr).utf8))) ?? []
    }

    func shouldBlock(url: URL, sourceURL: URL, type: RequestType) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let u = url.absoluteString
        let s = sourceURL.absoluteString
        let t = type.rawValue
        return u.withCString { urlPtr in
            s.withCString { sourcePtr in
                t.withCString { typePtr in
                    rain_engine_should_block(
                        engine,
                        urlPtr, u.utf8.count,
                        sourcePtr, s.utf8.count,
                        typePtr, t.utf8.count
                    )
                }
            }
        }
    }

    private func encodeJSONArray(_ values: [String]) -> String? {
        guard let data = try? JSONEncoder().encode(values) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
