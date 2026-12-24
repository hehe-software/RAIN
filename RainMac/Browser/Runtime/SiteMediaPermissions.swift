// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import AVFoundation
import Observation
import WebKit

struct MediaCaptureOrigin: Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int

    init(scheme: String, host: String, port: Int) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port == 0 ? (self.scheme == "https" ? 443 : 80) : port
    }

    init(_ origin: WKSecurityOrigin) {
        self.init(scheme: origin.protocol, host: origin.host, port: origin.port)
    }

    init?(_ url: URL) {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        self.init(scheme: scheme, host: host, port: url.port ?? 0)
    }

    var isEligible: Bool { !host.isEmpty && (scheme == "https" || (scheme == "http" && host == "localhost")) }
    var label: String {
        let authority = host.contains(":") ? "[\(host)]" : host
        return authority + ((scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? "" : ":\(port)")
    }
    var key: String { "\(scheme)://\(label)" }
}

enum MediaCaptureDevice: String, CaseIterable, Sendable { case camera, microphone }
enum MediaCaptureChoice: String, CaseIterable, Sendable { case ask = "Ask", allow = "Allow", deny = "Deny" }

protocol MediaCaptureSettingsStore: AnyObject {
    func choice(for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID) -> MediaCaptureChoice
    func setChoice(_ choice: MediaCaptureChoice, for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID)
}

final class MemoryMediaCaptureSettingsStore: MediaCaptureSettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: MediaCaptureChoice] = [:]
    private func key(_ origin: MediaCaptureOrigin, _ device: MediaCaptureDevice, _ profile: UUID) -> String {
        "\(profile)|\(origin.key)|\(device.rawValue)"
    }
    func choice(for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID) -> MediaCaptureChoice {
        lock.lock()
        defer { lock.unlock() }
        return values[key(origin, device, profileID)] ?? .ask
    }
    func setChoice(_ choice: MediaCaptureChoice, for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        values[key(origin, device, profileID)] = choice
    }
}

struct MediaCaptureDecision {
    enum Outcome { case grant, deny, prompt }
    let outcome: Outcome
    let blockedDevices: [MediaCaptureDevice]

    static func decide(origin: MediaCaptureOrigin, topLevel: MediaCaptureOrigin,
                       devices: [MediaCaptureDevice], isPrivate: Bool,
                       choice: (MediaCaptureDevice) -> MediaCaptureChoice,
                       authorization: (MediaCaptureDevice) -> AVAuthorizationStatus) -> Self {
        guard origin.isEligible, topLevel.isEligible, !devices.isEmpty else {
            return Self(outcome: .deny, blockedDevices: [])
        }
        let blocked = devices.filter { authorization($0) == .denied || authorization($0) == .restricted }
        if !blocked.isEmpty { return Self(outcome: .deny, blockedDevices: blocked) }
        if !isPrivate, devices.contains(where: { choice($0) == .deny }) { return Self(outcome: .deny, blockedDevices: []) }
        if isPrivate || devices.contains(where: { choice($0) != .allow }) { return Self(outcome: .prompt, blockedDevices: []) }
        return Self(outcome: .grant, blockedDevices: [])
    }
}

@MainActor @Observable
final class SiteMediaPermissions {
    static let shared = SiteMediaPermissions()
    var revision = 0
    private(set) var store: any MediaCaptureSettingsStore = MemoryMediaCaptureSettingsStore()
    func install(_ store: any MediaCaptureSettingsStore) { self.store = store; revision &+= 1 }
    func setChoice(_ choice: MediaCaptureChoice, for origin: MediaCaptureOrigin, device: MediaCaptureDevice, profileID: UUID) {
        store.setChoice(choice, for: origin, device: device, profileID: profileID)
        revision &+= 1
    }
}

/// This entry point is shared by the WKUIDelegate and the flow test. All UI and
/// cancellation pass through PageDialogs, including the macOS denial notice.
@MainActor
final class MediaCapturePermissions {
    let dialogs: PageDialogs
    let profileID: UUID
    let isPrivate: Bool
    let store: @MainActor () -> any MediaCaptureSettingsStore
    var authorization: (MediaCaptureDevice) -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: $0 == .camera ? .video : .audio)
    }
    var openSettings: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private(set) var requestedOrigins: [MediaCaptureOrigin] = []

    init(dialogs: PageDialogs, profileID: UUID, isPrivate: Bool,
         store: @escaping @MainActor () -> any MediaCaptureSettingsStore = { SiteMediaPermissions.shared.store }) {
        self.dialogs = dialogs; self.profileID = profileID; self.isPrivate = isPrivate; self.store = store
    }

    func request(origin: MediaCaptureOrigin, topLevel: MediaCaptureOrigin, devices: [MediaCaptureDevice],
                 answer: @escaping (WKPermissionDecision) -> Void) {
        if !requestedOrigins.contains(origin) {
            requestedOrigins.append(origin)
            SiteMediaPermissions.shared.revision &+= 1
        }
        let once = PageDialogAnswerOnce(answer)
        let site = origin == topLevel ? origin.label : "\(origin.label) in \(topLevel.label)"
        let equipment = devices == [.camera, .microphone] ? "camera and microphone" : (devices.first == .camera ? "camera" : "microphone")
        let request = PageDialogRequest(kind: .mediaCapture, title: "Allow \(site) to use your \(equipment)?",
            message: "", defaultText: nil, origin: origin.key, offersSuppression: false)
        // WebKit checks macOS access first. All requests Rain receives still wait
        // for visibility, even remembered Allow, then read the current site choice.
        dialogs.submit(request, resolveWithoutPresentation: {
            let result = MediaCaptureDecision.decide(origin: origin, topLevel: topLevel, devices: devices, isPrivate: self.isPrivate,
                choice: { self.store().choice(for: origin, device: $0, profileID: self.profileID) }, authorization: self.authorization)
            if !result.blockedDevices.isEmpty { self.notice(result.blockedDevices) }
            switch result.outcome {
            case .grant: return PageDialogResponse(accepted: true)
            case .deny: return PageDialogResponse()
            case .prompt: return nil
            }
        }) { response in
            // A dismissed sheet or cancelled queue entry never changes a site's choice.
            if !self.isPrivate, response.madeChoice {
                for device in devices {
                    self.store().setChoice(response.accepted ? .allow : .deny, for: origin, device: device, profileID: self.profileID)
                }
                SiteMediaPermissions.shared.revision &+= 1
            }
            let blocked = devices.filter { self.authorization($0) == .denied || self.authorization($0) == .restricted }
            if response.accepted, !blocked.isEmpty { self.notice(blocked) }
            once.answer(response.accepted && blocked.isEmpty ? .grant : .deny)
        }
    }

    func navigationStarted() {
        requestedOrigins.removeAll()
        SiteMediaPermissions.shared.revision &+= 1
    }

    private func notice(_ devices: [MediaCaptureDevice]) {
        let device = devices.first == .camera ? "Camera" : "Microphone"
        let request = PageDialogRequest(kind: .mediaAccessNotice, title: "macOS blocks Rain from using the \(device.lowercased())",
            message: "Open System Settings ▸ Privacy & Security to allow access.", defaultText: nil, origin: nil, offersSuppression: false)
        dialogs.submit(request) { response in
            guard response.accepted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(device)") else { return }
            self.openSettings(url)
        }
    }
}
