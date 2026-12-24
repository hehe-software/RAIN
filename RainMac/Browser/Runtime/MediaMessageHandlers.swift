// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

/// The page that receives a media report after the frame check.
@MainActor
protocol MediaReportPage: AnyObject {
    var mediaDocumentID: UInt { get }
    var isClosed: Bool { get }
    func acceptSidebarMedia(_ body: [String: Any], frame: WKFrameInfo)
    /// A frame's isolated world started (`ready`) at `path` in the tab, so Rain can reach it later.
    func noteSidebarMediaFrame(_ frame: WKFrameInfo, path: [Int])
    func acceptDetectedMedia(_ media: DetectedMedia, frame: WKFrameInfo)
}

/// A report is admitted only when its page URL is the frame WebKit reports.
/// The body does not choose the frame. A mismatched page URL adds nothing.
enum MediaReportAdmission {
    static func admit(_ body: [String: Any], frame: WKFrameInfo) -> DetectedMedia? {
        guard verified(body["verified"]),
              let frameURL = FrameIdentity.frameURL(frame),
              PlaylistPageKey.make(frameURL) != nil,
              let media = DetectedMedia.parse(body),
              PlaylistPageKey.matches(media.pageSrc, frameURL)
        else { return nil }
        return media
    }

    /// The isolated world sets this after it has read the element. A hint cannot.
    private static func verified(_ value: Any?) -> Bool {
        guard let boxed = value as? NSNumber, CFGetTypeID(boxed) == CFBooleanGetTypeID() else { return false }
        return boxed.boolValue
    }
}

@MainActor
final class MediaDetectHandler: NSObject, WKScriptMessageHandler {
    weak var page: (any MediaReportPage)?
    var onAdmitted: ((DetectedMedia) -> Void)?

    /// Synchronous on purpose. A `Task` hop from this callback runs inside the
    /// caller's MainActor task (an async test, or `evaluateJavaScript`) and
    /// corrupts that task's allocator.
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let body = message.body as? [String: Any] ?? [:]
        let frame = message.frameInfo
        let token = body["token"] as? String
        let document = body["document"] as? String
        guard token == BrowserScripts.launchToken else { return }
        if let page {
            guard !page.isClosed else { return }
            guard document == String(page.mediaDocumentID) else { return }
        }
        guard let media = MediaReportAdmission.admit(body, frame: frame) else { return }
        self.page?.acceptDetectedMedia(media, frame: frame)
        self.onAdmitted?(media)
    }
}

@MainActor
final class MediaEventHandler: NSObject, WKScriptMessageHandler {
    weak var page: (any MediaReportPage)?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let body = message.body as? [String: Any] ?? [:]
        let frame = message.frameInfo
        let token = body["token"] as? String
        let document = body["document"] as? String
        let event = MediaReportBounds.string(body["event"], limit: 32) ?? ""
        guard message.world == BrowserScripts.mediaWorld,
              token == BrowserScripts.launchToken, body["sidebar"] == nil,
              Self.isStateEvent(event) else { return }
        guard FrameIdentity.frameURL(frame) != nil else { return }
        if let page {
            guard !page.isClosed else { return }
            guard document == String(page.mediaDocumentID) else { return }
        }
        FilterLog.log("browser-media", event)
    }

    static func isStateEvent(_ event: String) -> Bool {
        switch event {
        case "play", "playing", "pause", "ended":
            return true
        default:
            return false
        }
    }
}

/// Only the isolated sidebar observer can reach this handler. The reply reconciles
/// the native navigation generation on first installation and BFCache restoration.
@MainActor
final class SidebarMediaHandler: NSObject, WKScriptMessageHandlerWithReply {
    weak var page: (any MediaReportPage)?

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard message.world == BrowserScripts.sidebarMediaWorld,
              let page, !page.isClosed,
              message.webView === message.frameInfo.webView,
              let body = message.body as? [String: Any],
              body["token"] as? String == BrowserScripts.launchToken else {
            replyHandler(nil, "Invalid sidebar source")
            return
        }
        if body["event"] as? String == "ready", body.count == 3 {
            // The frame's place in the tab when it started: up to 16 frame indexes from the top.
            guard let raw = body["path"] as? [NSNumber], raw.count <= 16,
                  raw.allSatisfy({ CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue >= 0
                                   && $0.doubleValue < 100_000 && $0.doubleValue == $0.doubleValue.rounded() }) else {
                replyHandler(nil, "Invalid sidebar source")
                return
            }
            page.noteSidebarMediaFrame(message.frameInfo, path: raw.map(\.intValue))
            replyHandler(String(page.mediaDocumentID), nil)
            return
        }
        guard body["document"] as? String == String(page.mediaDocumentID),
              let report = SidebarMediaState.validated(body) else {
            replyHandler(nil, "Invalid sidebar report")
            return
        }
        // WKFrameInfo supplies the action target, including opaque srcdoc frames.
        page.acceptSidebarMedia(report, frame: message.frameInfo)
        replyHandler(true, nil)
    }
}
