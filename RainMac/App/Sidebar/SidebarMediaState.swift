// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

/// Ephemeral state for one tab. No timers, storage, or page-world commands.
@MainActor
final class SidebarMediaState {
    struct Item {
        let key: String
        let frame: WKFrameInfo
        var title: String
        var playing: Bool
        var muted: Bool
        var volume: Double
        /// A `<video>`, which can float (mac-floating-videos), in whichever frame it plays.
        var isVideo: Bool
        var started: TimeInterval
        var audible: Bool { !muted && volume > 0 }
    }
    private var items: [String: Item] = [:]
    /// The element the user last controlled from the tile or ⌘P, and when. It keeps the
    /// tile while it exists, so a page's muted autoplay, or WebKit resuming one when
    /// the tab shows again, can't take Pause away from what the user is listening
    /// to. Only an audible element that starts later takes over.
    private var focus: (key: String, since: TimeInterval)?
    /// The tile's last command and what WebKit answered: "true", "false" (no element for
    /// the key) or the thrown error. Diagnostics only; nothing is persisted (task 3.50).
    private(set) var lastCommandOutcome = ""
    private var dismissed = false
    var onChange: (() -> Void)?
    /// An element left its document (`removed`): a float that follows it ends.
    var onMediaGone: ((String) -> Void)?
    /// The page asked for Picture in Picture on a video (`true`, during the user's click or key
    /// press) or to leave it (`false`), through its player's own button or menu
    /// (`pictureInPicture.js`, mac-floating-videos 1.D).
    var onPictureInPicture: ((_ key: String, _ frame: WKFrameInfo, _ enter: Bool) -> Void)?
    /// The video the user last right-clicked, and when: the page reports it before WebKit's
    /// menu opens, and WebKit's own Enter Picture in Picture item floats it (mac-floating-videos 1.C).
    struct MenuVideo {
        let key: String
        let frame: WKFrameInfo
        let at: TimeInterval
    }
    private var menuVideo: MenuVideo?

    /// The right-clicked video, reported at or after `since`; a menu takes it once.
    func takeMenuVideo(reportedSince since: TimeInterval) -> MenuVideo? {
        defer { menuVideo = nil }
        guard let menuVideo, menuVideo.at >= since else { return nil }
        return menuVideo
    }
    /// The element that floats (mac-floating-videos). It keeps its item when it ends or
    /// empties, so the Now Playing card goes on controlling it, as a player swapping its
    /// source keeps floating.
    var floatingKey: String?
    /// A subframe whose isolated world started, with its place in the tab then (frame indexes
    /// from the top). Rain asks it to host when a video below it floats; it checks its place again.
    struct KnownFrame {
        let info: WKFrameInfo
        let path: [Int]
    }
    /// The subframes whose isolated world started since the main document did, newest last
    /// (`sidebarMedia.js` `__rainSidebarMediaHost`). A frame that loads again shows twice;
    /// a frame that's gone answers nothing.
    private(set) var frames: [KnownFrame] = []
    static let frameLimit = 128

    func noteFrame(_ frame: WKFrameInfo, path: [Int]) {
        if frame.isMainFrame { frames.removeAll(); return }
        frames.append(KnownFrame(info: frame, path: path))
        if frames.count > Self.frameLimit { frames.removeFirst(frames.count - Self.frameLimit) }
    }

    func item(forKey key: String) -> Item? { items[key] }
    var current: Item? {
        guard !dismissed else { return nil }
        return tabItem
    }
    /// Tab audio controls remain available when the Now Playing tile is dismissed.
    var tabItem: Item? {
        if let focus, let item = items[focus.key] {
            let takeover = items.values
                .filter { $0.key != focus.key && $0.playing && $0.audible && $0.started > focus.since }
                .max { $0.started < $1.started }
            return takeover ?? item
        }
        return items.values.max {
            if $0.playing != $1.playing { return !$0.playing }
            if $0.audible != $1.audible { return !$0.audible }
            return $0.started < $1.started
        }
    }

    var playingCount: Int { items.values.filter(\.playing).count }
    var audibleCount: Int { items.values.filter { $0.playing && !$0.muted && $0.volume > 0 }.count }
    /// Pause is the action while the followed element plays or anything in the tab plays
    /// with sound (mac-now-playing D1). A muted decorative loop doesn't count.
    var isPlaying: Bool { tabItem?.playing == true || audibleCount > 0 }

    /// The tile's and ⌘P's title: the tab's, or the media's while the tab has none.
    static func displayTitle(tab: String, media: String) -> String {
        (tab.isEmpty || tab == "Rain") && !media.isEmpty ? media : tab
    }
    #if DEBUG
    /// Read-only report for diagnosing real WebKit flow failures in the test host.
    var diagnosticReport: String {
        items.values.map { "\($0.key): playing=\($0.playing), muted=\($0.muted), volume=\($0.volume)" }
            .sorted().joined(separator: "; ")
    }
    var diagnosticItems: [Item] { Array(items.values) }
    /// The last reports received, oldest first: key suffix, event, playing.
    private(set) var diagnosticEvents: [String] = []
    #endif

    func receive(_ body: [String: Any], frame: WKFrameInfo) {
        guard let body = Self.validated(body),
              let key = body["key"] as? String,
              let event = body["event"] as? String else { return }
        #if DEBUG
        diagnosticEvents.append("\(key.suffix(4)):\(event):\(body["playing"] as? Bool == true ? "P" : "-")")
        if diagnosticEvents.count > 40 { diagnosticEvents.removeFirst() }
        #endif
        if event == "contextmenu" {
            // Not a Now Playing item: a right-click doesn't make a paused video the tab's media.
            if body["video"] as? Bool == true {
                menuVideo = MenuVideo(key: key, frame: frame, at: ProcessInfo.processInfo.systemUptime)
            }
            return
        }
        if ["ended", "emptied"].contains(event), key == floatingKey, var item = items[key] {
            item.playing = false
            items[key] = item
        } else if ["removed", "ended", "emptied"].contains(event) {
            if event == "removed" { onMediaGone?(key) }
            items.removeValue(forKey: key)
            if focus?.key == key { focus = nil }
        } else {
            let old = items[key]
            let starts = (event == "play" || event == "playing") && body["playing"] as? Bool == true
            let restores = event == "restore"
            let asks = event == "floatrequest"
            guard old != nil || starts || restores || asks, items.count < 128 || old != nil else { return }
            if starts { dismissed = false }
            items[key] = Item(
                key: key, frame: frame,
                title: String((body["title"] as? String ?? "").prefix(512)),
                playing: body["playing"] as? Bool == true,
                muted: body["muted"] as? Bool == true,
                volume: (body["volume"] as? NSNumber)?.doubleValue ?? 0,
                isVideo: body["video"] as? Bool == true,
                started: starts || old == nil ? ProcessInfo.processInfo.systemUptime : (old?.started ?? 0)
            )
            if asks || event == "unfloatrequest" { onPictureInPicture?(key, frame, asks) }
        }
        onChange?()
    }

    /// Reject partial/coerced reports rather than giving absent values defaults.
    static func validated(_ body: [String: Any]) -> [String: Any]? {
        let fields: Set<String> = ["token", "document", "key", "event", "title", "playing", "muted", "volume", "video"]
        guard Set(body.keys) == fields,
              let token = body["token"] as? String, token.count <= 128,
              let document = body["document"] as? String, !document.isEmpty, document.count <= 32,
              document.allSatisfy({ $0.isASCII && $0.isNumber }),
              let key = body["key"] as? String, key.count == 65,
              key.split(separator: ":").count == 2,
              key.filter({ $0 != ":" }).allSatisfy({ $0.isASCII && $0.isHexDigit }),
              key[key.index(key.startIndex, offsetBy: 32)] == ":",
              let event = body["event"] as? String,
              ["play", "playing", "pause", "volumechange", "ended", "emptied", "enterpictureinpicture",
               "leavepictureinpicture", "loadedmetadata", "title", "removed", "restore",
               "floatrequest", "unfloatrequest", "contextmenu"].contains(event),
              let title = body["title"] as? String, title.utf16.count <= 512 else { return nil }
        for field in ["playing", "muted", "video"] {
            guard let value = body[field] as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        }
        guard let volume = body["volume"] as? NSNumber,
              CFGetTypeID(volume) != CFBooleanGetTypeID(),
              volume.doubleValue.isFinite, (0...1).contains(volume.doubleValue) else { return nil }
        var result = body
        result["title"] = title.unicodeScalars.map { scalar -> String in
            if CharacterSet.controlCharacters.contains(scalar) ||
               (0x202A...0x202E).contains(scalar.value) || (0x2066...0x2069).contains(scalar.value) {
                return " "
            }
            return String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return result
    }

    /// Play or Pause from the tile, its menu or ⌘P (mac-now-playing D1). Pause stops the
    /// followed element, then every media element in every frame of the tab: a page can
    /// hold a second player its own control doesn't reach (the paused-video bug,
    /// 2026-11-24). Play resumes only the followed element.
    func togglePlayback(in webView: WKWebView) async {
        guard tabItem != nil else { return }
        if isPlaying {
            _ = try? await command("pause", in: webView, forTab: true)
            await webView.pauseAllMediaPlayback()
        } else {
            _ = try? await command("play", in: webView, forTab: true)
        }
    }

    func dismiss() { dismissed = true; onChange?() }
    func reset() { items.removeAll(); focus = nil; menuVideo = nil; dismissed = false; onChange?() }

    @discardableResult
    func command(_ action: String, in webView: WKWebView, forTab: Bool = false) async throws -> Bool {
        if forTab && action == "mute" {
            // One command per isolated frame, with the same desired state for the whole tab.
            let action = audibleCount > 0 ? "muteAll" : "unmuteAll"
            var documents = Set<String>()
            var changed = false
            for item in Array(items.values) {
                let document = String(item.key.prefix(32))
                guard documents.insert(document).inserted else { continue }
                let result = try await webView.callAsyncJavaScript(
                    "return await window.__rainSidebarMedia(key, action);",
                    arguments: ["key": item.key, "action": action],
                    in: item.frame, contentWorld: BrowserScripts.sidebarMediaWorld
                )
                changed = result as? Bool == true || changed
            }
            return changed
        }
        guard let item = (forTab ? tabItem : current) else {
            lastCommandOutcome = "\(action): no item"
            return false
        }
        // The element the user controlled keeps the tile, whether from the tile or ⌘P.
        focus = (item.key, ProcessInfo.processInfo.systemUptime)
        do {
            let result = try await webView.callAsyncJavaScript(
                "return await window.__rainSidebarMedia(key, action);",
                arguments: ["key": item.key, "action": action],
                in: item.frame, contentWorld: BrowserScripts.sidebarMediaWorld
            )
            lastCommandOutcome = "\(action) key=\(item.key.suffix(8)): \(result as? Bool == true)"
            return result as? Bool == true
        } catch {
            lastCommandOutcome = "\(action) key=\(item.key.suffix(8)): error \(error.localizedDescription)"
            throw error
        }
    }
}
