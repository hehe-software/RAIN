// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Darwin
import Foundation
import WebKit

/// Debug-only passive media evidence for the QA bundle.
///
/// Compiled out of Release. Ordinary Debug launches (any bundle other than
/// `hehe.software.rain.mac.qa`, or that bundle without `--rain-media-observe`
/// and without Info.plist `RainQAMediaObserve`) never create a recorder, timer,
/// handler, or log file.
///
/// The injected script runs in the isolated world `RainQAMediaObservation`, so
/// it reads native DOM media properties rather than page-world mute overrides.
/// The message handler is registered only in that world.
#if DEBUG
enum MediaObservation {
    static func makeIfEnabled() -> Recorder? {
        guard Bundle.main.bundleIdentifier == Recorder.qaBundleID else { return nil }
        let argument = ProcessInfo.processInfo.arguments.contains("--rain-media-observe")
        let infoFlag = (Bundle.main.object(forInfoDictionaryKey: "RainQAMediaObserve") as? Bool) == true
        guard argument || infoFlag else { return nil }
        return Recorder()
    }

    /// Owns the content-world script, the log, and the session deadline.
    /// Retained by `WebHost.Coordinator`. Every entry point no-ops once closed
    /// or if the log could not be opened.
    final class Recorder {
        fileprivate static let qaBundleID = "hehe.software.rain.mac.qa"
        fileprivate static let world = WKContentWorld.world(name: "RainQAMediaObservation")
        fileprivate static let handlerName = "rainQAMedia"
        fileprivate static let sessionSeconds: TimeInterval = 600
        fileprivate static let maxBytes = 8 * 1024 * 1024
        fileprivate static let maxRecords = 10_000
        fileprivate static let endReserve = 192
        fileprivate static let maxCallbacksPerSecond = 64

        private let startedUptime: TimeInterval
        private let deadlineUptime: TimeInterval
        private let deadlineWallMs: Int64

        private var active = false
        private var fd: Int32 = -1
        private var bytesWritten = 0
        private var records = 0
        private var navigation = 0
        private var didRecordUserAgent = false
        private var rateWindowStart: TimeInterval = 0
        private var rateCount = 0

        private var proxy: MessageProxy?
        private var contentController: WKUserContentController?
        private weak var webView: WKWebView?
        private var timer: Timer?

        fileprivate init() {
            let now = ProcessInfo.processInfo.systemUptime
            startedUptime = now
            deadlineUptime = now + Self.sessionSeconds
            deadlineWallMs = Int64((Date().timeIntervalSince1970 * 1000).rounded()) + Int64(Self.sessionSeconds * 1000)
        }

        /// Call before `WKWebView` is created. Adds the isolated-world script
        /// and handler to `configuration` when the log file is open.
        func install(into configuration: WKWebViewConfiguration) {
            guard !active, fd < 0 else { return }
            guard openLog() else { return }
            let proxy = MessageProxy()
            proxy.recorder = self
            self.proxy = proxy
            let controller = configuration.userContentController
            contentController = controller
            controller.addUserScript(WKUserScript(
                source: Self.script(deadlineWallMs: deadlineWallMs),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: Self.world
            ))
            controller.add(proxy, contentWorld: Self.world, name: Self.handlerName)
            active = true
        }

        /// Call after the web view exists. Starts the deadline timer and reads
        /// `navigator.userAgent` once from the isolated world.
        func attach(_ webView: WKWebView) {
            guard active else { return }
            self.webView = webView
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
                guard let self else {
                    timer.invalidate()
                    return
                }
                self.enforceDeadline()
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
            let world = Self.world
            webView.evaluateJavaScript("navigator.userAgent", in: nil, in: world) { [weak self] result in
                let raw: String?
                if case .success(let value) = result {
                    raw = value as? String
                } else {
                    raw = nil
                }
                DispatchQueue.main.async { [weak self] in
                    self?.recordUserAgent(raw)
                }
            }
        }

        func teardown() {
            close(reason: "teardown")
        }

        func noteProvisional(_ webView: WKWebView) {
            guard acceptNative() else { return }
            navigation += 1
            emitNavigation(phase: "provisional", webView: webView, domain: nil, code: nil)
        }

        func noteCommitted(_ webView: WKWebView) {
            guard acceptNative() else { return }
            emitNavigation(phase: "committed", webView: webView, domain: nil, code: nil)
        }

        func noteFinished(_ webView: WKWebView) {
            guard acceptNative() else { return }
            emitNavigation(phase: "finished", webView: webView, domain: nil, code: nil)
        }

        func noteFailure(_ webView: WKWebView, error: Error) {
            guard acceptNative() else { return }
            let nsError = error as NSError
            emitNavigation(
                phase: "failure",
                webView: webView,
                domain: Self.errorDomain(nsError.domain),
                code: nsError.code
            )
        }

        func noteTerminated(_ webView: WKWebView) {
            guard acceptNative() else { return }
            emitNavigation(phase: "processTerminated", webView: webView, domain: nil, code: nil)
        }

        fileprivate func receive(name: String, body: Any) {
            guard active, name == Self.handlerName else { return }
            if ProcessInfo.processInfo.systemUptime >= deadlineUptime {
                close(reason: "deadline")
                return
            }
            guard allowCallback() else { return }
            guard let fields = Self.sampleRecord(from: body) else { return }
            emit(fields)
        }

        private func acceptNative() -> Bool {
            guard active else { return false }
            if ProcessInfo.processInfo.systemUptime >= deadlineUptime {
                close(reason: "deadline")
                return false
            }
            return true
        }

        private func enforceDeadline() {
            guard active else { return }
            if ProcessInfo.processInfo.systemUptime >= deadlineUptime {
                close(reason: "deadline")
            }
        }

        private func allowCallback() -> Bool {
            let now = ProcessInfo.processInfo.systemUptime
            if rateWindowStart == 0 || now - rateWindowStart >= 1 {
                rateWindowStart = now
                rateCount = 0
            }
            rateCount += 1
            return rateCount <= Self.maxCallbacksPerSecond
        }

        private func recordUserAgent(_ raw: String?) {
            guard active, !didRecordUserAgent else { return }
            didRecordUserAgent = true
            if let userAgent = Self.printableASCII(raw, maxCharacters: 256) {
                emit(["kind": "userAgent", "available": true, "userAgent": userAgent])
            } else {
                emit(["kind": "userAgent", "available": false])
            }
        }

        private func emitNavigation(phase: String, webView: WKWebView, domain: String?, code: Int?) {
            var fields: [String: Any] = [
                "kind": "navigation",
                "phase": phase,
                "navigation": navigation,
                "boundsWidth": Self.boundsComponent(webView.bounds.width),
                "boundsHeight": Self.boundsComponent(webView.bounds.height),
                "hidden": webView.isHidden,
            ]
            if let domain {
                fields["errorDomain"] = domain
                fields["errorCode"] = code ?? 0
            }
            emit(fields)
        }

        private func emit(_ fields: [String: Any]) {
            guard active else { return }
            var record = fields
            record["v"] = 1
            record["elapsedMs"] = elapsedMs()
            guard let line = Self.encode(record) else { return }
            if records >= Self.maxRecords - 1 {
                close(reason: "recordCap")
                return
            }
            if bytesWritten + line.count > Self.maxBytes - Self.endReserve {
                close(reason: "byteCap")
                return
            }
            if !writeLine(line) {
                close(reason: "io")
            }
        }

        private func close(reason: String) {
            guard active else { return }
            active = false
            timer?.invalidate()
            timer = nil
            let end: [String: Any] = [
                "v": 1,
                "elapsedMs": elapsedMs(),
                "kind": "end",
                "reason": reason,
            ]
            if let line = Self.encode(end), records < Self.maxRecords, bytesWritten + line.count <= Self.maxBytes {
                _ = writeLine(line)
            }
            if fd >= 0 {
                _ = Darwin.close(fd)
                fd = -1
            }
            contentController?.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: Self.world)
            proxy?.recorder = nil
            proxy = nil
            contentController = nil
            webView = nil
        }

        private func elapsedMs() -> Int {
            let ms = (ProcessInfo.processInfo.systemUptime - startedUptime) * 1000
            guard ms.isFinite, ms > 0 else { return 0 }
            if ms >= Double(Int.max) { return Int.max }
            return Int(ms.rounded())
        }

        private func openLog() -> Bool {
            do {
                let base = try FileManager.default.url(
                    for: .libraryDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )
                let directory = base
                    .appendingPathComponent("Logs", isDirectory: true)
                    .appendingPathComponent("RainQA", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
                let url = directory.appendingPathComponent("media-\(UUID().uuidString).jsonl")
                let opened = url.path.withCString { path in
                    Darwin.open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
                }
                guard opened >= 0 else { return false }
                if fchmod(opened, 0o600) != 0 {
                    _ = Darwin.close(opened)
                    _ = url.path.withCString { unlink($0) }
                    return false
                }
                fd = opened
                return true
            } catch {
                return false
            }
        }

        private func writeLine(_ line: Data) -> Bool {
            guard fd >= 0 else { return false }
            let written = line.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                var sent = 0
                while sent < buffer.count {
                    let count = Darwin.write(fd, base.advanced(by: sent), buffer.count - sent)
                    if count < 0 {
                        if errno == EINTR { continue }
                        return -1
                    }
                    if count == 0 { return -1 }
                    sent += count
                }
                return sent
            }
            guard written == line.count else { return false }
            bytesWritten += written
            records += 1
            return true
        }

        private static func encode(_ record: [String: Any]) -> Data? {
            guard JSONSerialization.isValidJSONObject(record),
                  var data = try? JSONSerialization.data(
                    withJSONObject: record,
                    options: [.sortedKeys, .withoutEscapingSlashes]
                  )
            else { return nil }
            data.append(0x0A)
            return data
        }

        private static func boundsComponent(_ value: CGFloat) -> Int {
            guard value.isFinite, value > 0 else { return 0 }
            return min(Int(value.rounded()), 100_000)
        }

        private static func errorDomain(_ domain: String) -> String {
            let clipped = prefix(domain, maxCharacters: 64)
            var out = ""
            for scalar in clipped.unicodeScalars where isDomainScalar(scalar) {
                out.unicodeScalars.append(scalar)
            }
            return out.isEmpty ? "unknown" : out
        }

        private static func printableASCII(_ value: String?, maxCharacters: Int) -> String? {
            guard let value else { return nil }
            var out = ""
            for scalar in prefix(value, maxCharacters: maxCharacters).unicodeScalars {
                let code = scalar.value
                if code >= 0x20 && code <= 0x7e {
                    out.unicodeScalars.append(scalar)
                }
            }
            return out.isEmpty ? nil : out
        }

        /// Rebuilds a sample from known scalars. Returns nil when the body is
        /// not the sample schema. `observation` is `missing` only when `media`
        /// was omitted; an array (including empty) is `present`.
        private static func sampleRecord(from body: Any) -> [String: Any]? {
            guard let dict = body as? [String: Any] else { return nil }
            guard dict["kind"] as? String == "sample" else { return nil }
            guard let readyState = dict["readyState"] as? String,
                  readyState == "loading" || readyState == "interactive" || readyState == "complete"
            else { return nil }
            guard let visibilityState = dict["visibilityState"] as? String,
                  visibilityState == "visible" || visibilityState == "hidden" || visibilityState == "prerender"
            else { return nil }
            guard let documentID = opaque(dict["documentID"], maxCharacters: 64) else { return nil }
            guard let elementCount = whole(dict["elementCount"], range: 0...10_000_000) else { return nil }

            var record: [String: Any] = [
                "kind": "sample",
                "readyState": readyState,
                "visibilityState": visibilityState,
                "documentID": documentID,
                "elementCount": elementCount,
            ]
            if dict.keys.contains("media") {
                guard let list = dict["media"] as? [Any] else { return nil }
                var items: [[String: Any]] = []
                for entry in list.prefix(8) {
                    if let item = mediaItem(entry) {
                        items.append(item)
                    }
                }
                record["observation"] = "present"
                record["media"] = items
            } else {
                record["observation"] = "missing"
            }
            return record
        }

        private static func mediaItem(_ value: Any) -> [String: Any]? {
            guard let dict = value as? [String: Any] else { return nil }
            guard let id = opaque(dict["id"], maxCharacters: 32) else { return nil }
            guard let tag = dict["tag"] as? String, tag == "video" || tag == "audio" else { return nil }
            guard let paused = jsonBool(dict["paused"]),
                  let ended = jsonBool(dict["ended"]),
                  let muted = jsonBool(dict["muted"]),
                  let volume = unitInterval(dict["volume"]),
                  let currentTime = seconds(dict["currentTime"]),
                  let readyState = whole(dict["readyState"], range: 0...4),
                  let networkState = whole(dict["networkState"], range: 0...3)
            else { return nil }

            var item: [String: Any] = [
                "id": id,
                "tag": tag,
                "paused": paused,
                "ended": ended,
                "muted": muted,
                "volume": volume,
                "currentTime": currentTime,
                "readyState": readyState,
                "networkState": networkState,
            ]
            if dict.keys.contains("duration") {
                guard let duration = seconds(dict["duration"]) else { return nil }
                item["duration"] = duration
            }
            guard tag == "audio" || attachVideoFields(dict, to: &item) else { return nil }
            return item
        }

        private static func attachVideoFields(_ dict: [String: Any], to item: inout [String: Any]) -> Bool {
            guard let width = whole(dict["videoWidth"], range: 0...16_384),
                  let height = whole(dict["videoHeight"], range: 0...16_384)
            else { return false }
            item["videoWidth"] = width
            item["videoHeight"] = height
            let hasTotal = dict.keys.contains("totalVideoFrames")
            let hasDropped = dict.keys.contains("droppedVideoFrames")
            if !hasTotal && !hasDropped { return true }
            guard hasTotal, hasDropped,
                  let total = whole(dict["totalVideoFrames"], range: 0...2_000_000_000),
                  let dropped = whole(dict["droppedVideoFrames"], range: 0...2_000_000_000)
            else { return false }
            item["totalVideoFrames"] = total
            item["droppedVideoFrames"] = dropped
            return true
        }

        private static func opaque(_ value: Any?, maxCharacters: Int) -> String? {
            guard let raw = value as? String else { return nil }
            var out = ""
            for scalar in prefix(raw, maxCharacters: maxCharacters).unicodeScalars where isOpaqueScalar(scalar) {
                out.unicodeScalars.append(scalar)
            }
            return out.isEmpty ? nil : out
        }

        private static func prefix(_ value: String, maxCharacters: Int) -> Substring {
            var count = 0
            var end = value.startIndex
            while end < value.endIndex && count < maxCharacters {
                end = value.index(after: end)
                count += 1
            }
            return value[..<end]
        }

        private static func isOpaqueScalar(_ scalar: Unicode.Scalar) -> Bool {
            let code = scalar.value
            return (code >= 48 && code <= 57)
                || (code >= 65 && code <= 90)
                || (code >= 97 && code <= 122)
                || scalar == "-"
                || scalar == "_"
        }

        private static func isDomainScalar(_ scalar: Unicode.Scalar) -> Bool {
            isOpaqueScalar(scalar) || scalar == "."
        }

        private static func jsonBool(_ value: Any?) -> Bool? {
            guard let number = value as? NSNumber else { return nil }
            guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }

        private static func finiteNumber(_ value: Any?) -> Double? {
            guard let number = value as? NSNumber else { return nil }
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            guard double.isFinite else { return nil }
            return double
        }

        private static func unitInterval(_ value: Any?) -> Double? {
            guard let double = finiteNumber(value), double >= 0, double <= 1 else { return nil }
            return (double * 1000).rounded() / 1000
        }

        private static func seconds(_ value: Any?) -> Double? {
            guard let double = finiteNumber(value), double >= 0, double <= 1_000_000 else { return nil }
            return (double * 1000).rounded() / 1000
        }

        private static func whole(_ value: Any?, range: ClosedRange<Int>) -> Int? {
            guard let double = finiteNumber(value) else { return nil }
            guard double >= Double(range.lowerBound), double <= Double(range.upperBound) else { return nil }
            let rounded = Int(double.rounded())
            guard abs(double - Double(rounded)) < 0.000_001, range.contains(rounded) else { return nil }
            return rounded
        }

        private static func script(deadlineWallMs: Int64) -> String {
            let source = #"""
            (() => {
              if (window.__rainQAMediaObserve) return;
              try { Object.defineProperty(window, "__rainQAMediaObserve", { value: true }); }
              catch (e) { return; }

              const DEADLINE = __DEADLINE__;
              const ids = new WeakMap();
              let seq = 0;
              let timer = 0;

              function makeDocumentID() {
                try {
                  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
                    return crypto.randomUUID();
                  }
                } catch (e) {}
                return "d" + Math.random().toString(36).slice(2, 14);
              }
              const documentID = makeDocumentID();

              function finite(value) {
                return typeof value === "number" && Number.isFinite(value);
              }

              function localID(el) {
                let id = ids.get(el);
                if (!id) {
                  seq += 1;
                  id = "m" + seq.toString(36);
                  ids.set(el, id);
                }
                return id;
              }

              function sampleMedia(el) {
                try {
                  const tagName = el && el.tagName;
                  const tag = tagName === "VIDEO" ? "video" : (tagName === "AUDIO" ? "audio" : "");
                  if (!tag) return null;
                  const paused = el.paused;
                  const ended = el.ended;
                  const muted = el.muted;
                  const volume = el.volume;
                  const currentTime = el.currentTime;
                  const readyState = el.readyState;
                  const networkState = el.networkState;
                  if (typeof paused !== "boolean" || typeof ended !== "boolean" || typeof muted !== "boolean") return null;
                  if (!finite(volume) || !finite(currentTime) || !finite(readyState) || !finite(networkState)) return null;
                  const item = {
                    id: localID(el),
                    tag: tag,
                    paused: paused,
                    ended: ended,
                    muted: muted,
                    volume: volume,
                    currentTime: currentTime,
                    readyState: readyState,
                    networkState: networkState
                  };
                  if (finite(el.duration)) item.duration = el.duration;
                  if (tag === "video") {
                    const videoWidth = el.videoWidth;
                    const videoHeight = el.videoHeight;
                    if (!finite(videoWidth) || !finite(videoHeight)) return null;
                    item.videoWidth = videoWidth;
                    item.videoHeight = videoHeight;
                    if (typeof el.getVideoPlaybackQuality === "function") {
                      const quality = el.getVideoPlaybackQuality();
                      if (quality && finite(quality.totalVideoFrames) && finite(quality.droppedVideoFrames)) {
                        item.totalVideoFrames = quality.totalVideoFrames;
                        item.droppedVideoFrames = quality.droppedVideoFrames;
                      }
                    }
                  }
                  return item;
                } catch (e) {
                  return null;
                }
              }

              function sample() {
                const payload = {
                  kind: "sample",
                  readyState: document.readyState,
                  visibilityState: document.visibilityState,
                  documentID: documentID
                };
                try { payload.elementCount = document.getElementsByTagName("*").length; }
                catch (e) { return null; }
                try {
                  const nodes = document.querySelectorAll("video, audio");
                  const media = [];
                  const limit = nodes.length < 8 ? nodes.length : 8;
                  for (let index = 0; index < limit; index += 1) {
                    const item = sampleMedia(nodes[index]);
                    if (item) media.push(item);
                  }
                  payload.media = media;
                } catch (e) {}
                return payload;
              }

              function post() {
                const payload = sample();
                if (!payload) return;
                try { webkit.messageHandlers.rainQAMedia.postMessage(payload); }
                catch (e) { stop(); }
              }

              function stop() {
                if (!timer) return;
                clearInterval(timer);
                timer = 0;
              }

              function start() {
                if (timer || Date.now() >= DEADLINE) return;
                post();
                timer = setInterval(() => {
                  if (Date.now() >= DEADLINE) { stop(); return; }
                  post();
                }, 1000);
              }

              window.addEventListener("pagehide", stop);
              window.addEventListener("pageshow", start);
              start();
            })();
            """#
            return source.replacingOccurrences(of: "__DEADLINE__", with: String(deadlineWallMs))
        }
    }

    /// Retained by WebKit. Does not retain the recorder.
    private final class MessageProxy: NSObject, WKScriptMessageHandler {
        weak var recorder: Recorder?

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            let name = message.name
            let body = message.body
            guard let recorder else { return }
            if Thread.isMainThread {
                recorder.receive(name: name, body: body)
            } else {
                DispatchQueue.main.async { [weak recorder] in
                    recorder?.receive(name: name, body: body)
                }
            }
        }
    }
}
#endif
