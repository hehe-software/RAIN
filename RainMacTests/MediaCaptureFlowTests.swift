// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AVFoundation
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class MediaCaptureFlowTests: XCTestCase {
    private final class Prompt: PageDialogPresenting {
        var requests: [PageDialogRequest] = []
        var pending: ((PageDialogResponse) -> Void)?
        var dismissals = 0
        func present(_ request: PageDialogRequest, in window: NSWindow,
                     answer: @escaping (PageDialogResponse) -> Void) -> () -> Void {
            requests.append(request)
            pending = answer
            return { self.dismissals += 1 }
        }
        func respond(_ allow: Bool) {
            let callback = pending
            pending = nil
            callback?(PageDialogResponse(accepted: allow, madeChoice: true))
        }
    }

    func testAskOnceRememberAndStayPrivate() throws {
        let store = MemoryMediaCaptureSettingsStore()
        let previous = SiteMediaPermissions.shared.store
        SiteMediaPermissions.shared.install(store)
        defer { SiteMediaPermissions.shared.install(previous) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var shown = true
        let dialogs = PageDialogs(window: { window }, shown: { shown })
        let prompt = Prompt()
        dialogs.presenter = prompt
        let profile = BrowserProfile.personalID
        let permissions = MediaCapturePermissions(dialogs: dialogs, profileID: profile, isPrivate: false, store: { store })
        var status: AVAuthorizationStatus = .authorized
        permissions.authorization = { $0 == .camera ? .authorized : status }
        let first = MediaCaptureOrigin(scheme: "https", host: "meet.google.com", port: 443)
        let second = MediaCaptureOrigin(scheme: "https", host: "zoom.us", port: 443)
        let devices: [MediaCaptureDevice] = [.camera, .microphone]
        var results: [WKPermissionDecision] = []
        func request(_ origin: MediaCaptureOrigin, top: MediaCaptureOrigin? = nil) {
            permissions.request(origin: origin, topLevel: top ?? origin, devices: devices) { results.append($0) }
        }
        defer { dialogs.close(); window.close() }

        request(first)
        XCTAssertTrue(results.isEmpty)
        XCTAssertEqual(prompt.requests.count, 1)
        prompt.respond(true)
        XCTAssertEqual(results, [.grant])
        request(first)
        XCTAssertEqual(results, [.grant, .grant])
        XCTAssertEqual(prompt.requests.count, 1)

        let privatePermissions = MediaCapturePermissions(dialogs: dialogs, profileID: profile, isPrivate: true, store: { store })
        privatePermissions.authorization = { _ in .authorized }
        privatePermissions.request(origin: first, topLevel: first, devices: devices) { results.append($0) }
        XCTAssertEqual(prompt.requests.count, 2)
        prompt.respond(false)
        XCTAssertEqual(results.last, .deny)
        XCTAssertEqual(store.choice(for: first, device: .camera, profileID: profile), .allow)
        privatePermissions.request(origin: second, topLevel: second, devices: devices) { results.append($0) }
        prompt.respond(true)
        XCTAssertEqual(store.choice(for: second, device: .camera, profileID: profile), .ask)

        request(second, top: first)
        XCTAssertTrue(prompt.requests.last?.title.contains("zoom.us in meet.google.com") == true)
        prompt.respond(false)
        let count = prompt.requests.count
        request(second)
        XCTAssertEqual(results.last, .deny)
        XCTAssertEqual(prompt.requests.count, count)

        // Change both devices to Ask through the actual popover actions.
        let session = BrowserSession(committedURL: URL(string: second.key))
        defer { session.close() }
        let popover = ShieldsPopoverController(session: session, openSettings: {})
        popover.mediaAuthorization = { _ in .authorized }
        popover.loadViewIfNeeded()
        for popup in [popover.cameraPopUp, popover.microphonePopUp] {
            popup.selectItem(withTitle: "Ask")
            XCTAssertTrue(popup.sendAction(popup.action, to: popup.target))
        }
        XCTAssertEqual(store.choice(for: second, device: .microphone, profileID: profile), .ask)
        // The popover can explain system denials even when WebKit never delegates.
        popover.mediaAuthorization = { $0 == .camera ? .denied : .restricted }
        popover.refresh()
        XCTAssertTrue(popover.cameraPopUp.isHidden || popover.cameraPopUp.superview?.isHidden == true)
        XCTAssertTrue(popover.microphonePopUp.isHidden || popover.microphonePopUp.superview?.isHidden == true)
        XCTAssertFalse(popover.cameraBlockedLabel.isHidden)
        XCTAssertFalse(popover.microphoneBlockedLabel.isHidden)
        var popoverSettingsURLs: [URL] = []
        popover.openMediaSettings = { popoverSettingsURLs.append($0) }
        for button in [popover.cameraSettingsButton, popover.microphoneSettingsButton] {
            XCTAssertFalse(button.isHidden)
            XCTAssertTrue(button.sendAction(button.action, to: button.target))
        }
        XCTAssertEqual(popoverSettingsURLs.map { $0.absoluteString.components(separatedBy: "Privacy_").last },
                       ["Camera", "Microphone"])
        popover.mediaAuthorization = { _ in .authorized }
        popover.refresh()
        XCTAssertFalse(popover.cameraPopUp.superview?.isHidden == true)
        XCTAssertTrue(popover.cameraBlockedLabel.isHidden)
        request(second)
        XCTAssertEqual(prompt.requests.count, count + 1)
        prompt.respond(true)

        // A combined request fails if either stored device is Deny.
        store.setChoice(.deny, for: second, device: .microphone, profileID: profile)
        request(second)
        XCTAssertEqual(results.last, .deny)
        XCTAssertEqual(prompt.requests.count, count + 1)

        // Mixed macOS access still refuses a request WebKit passes to Rain.
        status = .denied
        request(first)
        XCTAssertEqual(results.last, .deny)
        XCTAssertEqual(prompt.requests.last?.kind, .mediaAccessNotice)
        var settingsURL: URL?
        permissions.openSettings = { settingsURL = $0 }
        prompt.respond(true)
        XCTAssertTrue(settingsURL?.absoluteString.hasSuffix("Privacy_Microphone") == true)
        status = .authorized

        let insecure = MediaCaptureOrigin(scheme: "http", host: "example.com", port: 80)
        let beforeInsecure = prompt.requests.count
        request(insecure)
        XCTAssertEqual(results.last, .deny)
        XCTAssertEqual(prompt.requests.count, beforeInsecure)
        let otherProfile = UUID()
        XCTAssertEqual(store.choice(for: first, device: .camera, profileID: otherProfile), .ask)

        // A remembered Allow must wait for visibility, without presenting a prompt.
        shown = false
        let beforeAllowedBackground = results.count
        let beforeAllowedPrompts = prompt.requests.count
        request(first)
        XCTAssertEqual(results.count, beforeAllowedBackground)
        XCTAssertEqual(prompt.requests.count, beforeAllowedPrompts)
        shown = true
        PageDialogQueue.shared.pump()
        XCTAssertEqual(results.count, beforeAllowedBackground + 1)
        XCTAssertEqual(results.last, .grant)
        XCTAssertEqual(prompt.requests.count, beforeAllowedPrompts)

        // Another tab changes Ask to Deny while this request is waiting.
        store.setChoice(.ask, for: second, device: .microphone, profileID: profile)
        shown = false
        let beforeChangedChoice = results.count
        request(second)
        let otherDialogs = PageDialogs(window: { window }, shown: { true })
        otherDialogs.presenter = prompt
        defer { otherDialogs.close() }
        let otherPermissions = MediaCapturePermissions(dialogs: otherDialogs, profileID: profile,
                                                       isPrivate: false, store: { store })
        otherPermissions.authorization = { _ in .authorized }
        otherPermissions.request(origin: second, topLevel: second, devices: devices) { results.append($0) }
        prompt.respond(false)
        XCTAssertEqual(results.count, beforeChangedChoice + 1)
        let beforeDequeuePrompts = prompt.requests.count
        shown = true
        PageDialogQueue.shared.pump()
        XCTAssertEqual(results.count, beforeChangedChoice + 2)
        XCTAssertEqual(results.last, .deny)
        XCTAssertEqual(prompt.requests.count, beforeDequeuePrompts)

        // Ask also becomes Allow without a prompt when the waiting tab is shown.
        for device in devices { store.setChoice(.ask, for: second, device: device, profileID: profile) }
        shown = false
        let beforeChangedAllow = results.count
        request(second)
        for device in devices { store.setChoice(.allow, for: second, device: device, profileID: profile) }
        shown = true
        PageDialogQueue.shared.pump()
        XCTAssertEqual(results.count, beforeChangedAllow + 1)
        XCTAssertEqual(results.last, .grant)
        XCTAssertEqual(prompt.requests.count, beforeDequeuePrompts)

        // Exercise the wrapper itself: queue lifetime guards cannot mask a double answer.
        var guardedAnswers: [WKPermissionDecision] = []
        let once = PageDialogAnswerOnce<WKPermissionDecision> { guardedAnswers.append($0) }
        once.answer(.grant)
        once.answer(.deny)
        XCTAssertEqual(guardedAnswers, [.grant])

        store.setChoice(.ask, for: second, device: .microphone, profileID: profile)
        shown = false
        let beforeBackground = results.count
        let beforePrompts = prompt.requests.count
        request(second)
        XCTAssertEqual(results.count, beforeBackground)
        XCTAssertEqual(prompt.requests.count, beforePrompts)
        shown = true
        PageDialogQueue.shared.pump()
        XCTAssertEqual(prompt.requests.count, beforePrompts + 1)
        let stale = prompt.pending
        dialogs.committed()
        XCTAssertEqual(results.count, beforeBackground + 1)
        XCTAssertEqual(results.last, .deny)
        stale?(PageDialogResponse(accepted: true, madeChoice: true))
        XCTAssertEqual(results.count, beforeBackground + 1)
        XCTAssertEqual(store.choice(for: second, device: .microphone, profileID: profile), .ask)

        request(second)
        let lateAnswer = prompt.pending
        let beforeClose = results.count
        dialogs.close()
        XCTAssertEqual(results.count, beforeClose + 1)
        XCTAssertEqual(results.last, .deny)
        lateAnswer?(PageDialogResponse(accepted: true, madeChoice: true))
        dialogs.close()
        XCTAssertEqual(results.count, beforeClose + 1)
    }
}
