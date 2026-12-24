// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import RaindropDarkMode
import AppKit
import AVFoundation
import Security
import SecurityInterface

/// The per-site Shields popover (design redline 3.11). Reads the page's resolved
/// `SiteShieldSettings` and the session's live page count; every change goes through
/// `SiteShields.setShields` with the page's browsing context, so a private window
/// writes only that epoch's overlay and never persists.
@MainActor
final class ShieldsPopoverController: NSViewController, NSPopoverDelegate {
    // tokens: `ChromeTokens` lands with UX-1; until then these local constants carry the redline values.
    private enum Layout {
        static let width: CGFloat = 320
        static let headerHeight: CGFloat = 44
        static let gutter: CGFloat = 12 // tokens space.12
        static let rowGap: CGFloat = 8 // tokens space.8
        static let optionColGap: CGFloat = 10 // tokens space.gutter
        static let icon: CGFloat = 16 // tokens favicon in rows
    }

    private let session: BrowserSession
    private let favicon: NSImage?
    private let openSettings: () -> Void

    private let iconView = NSImageView()
    let hostLabel = NSTextField(labelWithString: "")
    let shieldSwitch = NSSwitch()
    let countLabel = NSTextField(labelWithString: "")
    let countDetail = NSTextField(labelWithString: "")
    let adsPopUp = NSPopUpButton()
    let fingerprintingPopUp = NSPopUpButton()
    let cookiesPopUp = NSPopUpButton()

    let connectionTitle = NSTextField(labelWithString: "")
    let connectionDetail = NSTextField(wrappingLabelWithString: "")
    let certificateSummary = NSTextField(wrappingLabelWithString: "")
    let certificateButton = NSButton(title: "Show Certificate", target: nil, action: nil)
    private let connectionSection = NSStackView()
    private let mediaSection = NSStackView()
    private let optionsGrid = NSGridView()
    private var permissionRows: [NSGridRow] = []
    private let mediaOriginPopUp = NSPopUpButton()
    let darkModePopUp = NSPopUpButton()
    let nativeDarkNote = NSTextField(wrappingLabelWithString: "This site uses its own dark theme.")
    let cameraPopUp = NSPopUpButton()
    let microphonePopUp = NSPopUpButton()
    let cameraBlockedLabel = NSTextField(wrappingLabelWithString: "macOS blocks Rain from using the camera")
    let microphoneBlockedLabel = NSTextField(wrappingLabelWithString: "macOS blocks Rain from using the microphone")
    let cameraSettingsButton = NSButton(title: "Open System Settings…", target: nil, action: nil)
    let microphoneSettingsButton = NSButton(title: "Open System Settings…", target: nil, action: nil)
    var mediaAuthorization: (MediaCaptureDevice) -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: $0 == .camera ? .video : .audio)
    }
    var openMediaSettings: (URL) -> Void = { NSWorkspace.shared.open($0) }
    private let muteCaptureButton = NSButton(title: "Mute", target: nil, action: nil)
    private let stopCaptureButton = NSButton(title: "Stop", target: nil, action: nil)
    private var mediaOrigins: [MediaCaptureOrigin] = []
    private var certificatePanel: SFCertificateTrustPanel?

    private(set) var isShown = false
    private var observationGeneration = 0
    private let popoverMotion = PanelPopoverMotion()

    init(session: BrowserSession, favicon: NSImage? = nil, openSettings: @escaping () -> Void) {
        self.session = session
        self.favicon = favicon
        self.openSettings = openSettings
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("ShieldsPopoverController is created in code")
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        let connectionCaption = NSTextField(labelWithString: "Connection")
        connectionCaption.font = .systemFont(ofSize: 13, weight: .semibold)
        connectionTitle.font = .systemFont(ofSize: 13)
        for label in [connectionDetail, certificateSummary] {
            label.font = .systemFont(ofSize: 11)
            label.textColor = .secondaryLabelColor
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        certificateButton.target = self
        certificateButton.action = #selector(showCertificate(_:))
        connectionSection.orientation = .vertical
        connectionSection.alignment = .leading
        connectionSection.spacing = Layout.rowGap
        for item in [connectionCaption, connectionTitle, connectionDetail, certificateSummary, certificateButton] {
            connectionSection.addArrangedSubview(item)
        }
        connectionSection.translatesAutoresizingMaskIntoConstraints = false
        for label in [connectionDetail, certificateSummary] {
            label.widthAnchor.constraint(equalTo: connectionSection.widthAnchor).isActive = true
        }


        hostLabel.font = .systemFont(ofSize: 13, weight: .semibold) // tokens type Section header
        hostLabel.lineBreakMode = .byTruncatingMiddle
        hostLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countLabel.font = .systemFont(ofSize: 13) // tokens type Row title
        countDetail.font = .systemFont(ofSize: 11) // tokens type Secondary line
        countDetail.textColor = .secondaryLabelColor

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: Layout.icon),
            iconView.heightAnchor.constraint(equalToConstant: Layout.icon),
        ])

        shieldSwitch.target = self
        shieldSwitch.action = #selector(shieldToggled(_:))
        shieldSwitch.setAccessibilityTitle("Shields for this site")

        let header = NSStackView()
        header.setViews([iconView, hostLabel], in: .leading)
        header.setViews([shieldSwitch], in: .trailing)
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = Layout.rowGap
        header.translatesAutoresizingMaskIntoConstraints = false
        header.heightAnchor.constraint(equalToConstant: Layout.headerHeight).isActive = true
        hostLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let count = NSStackView(views: [countLabel, countDetail])
        count.orientation = .vertical
        count.alignment = .leading
        count.spacing = 2 // tokens space.2

        let settingsButton = NSButton(title: "Shields Settings…", target: self, action: #selector(openShieldsSettings(_:)))
        settingsButton.bezelStyle = .rounded
        settingsButton.controlSize = .small
        settingsButton.setAccessibilityLabel("Open Shields Settings")

        let grid = optionsGrid
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = Layout.rowGap
        grid.columnSpacing = Layout.optionColGap
        // Merged section rows share the same grid as every option, so all six
        // pop-ups use one control column, including permissions and appearance.
        func fullRow(_ view: NSView) {
            let row = grid.addRow(with: [view, NSGridCell.emptyContentView])
            row.mergeCells(in: NSRange(location: 0, length: 2))
            grid.cell(for: view)?.xPlacement = .fill
        }
        func caption(_ title: String, separator: Bool = true) {
            if separator {
                let line = NSBox()
                line.boxType = .separator
                fullRow(line)
                grid.row(at: grid.numberOfRows - 1).topPadding = 4
            }
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            fullRow(label)
        }
        func option(_ title: String, _ popup: NSPopUpButton) -> NSGridRow {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 13)
            label.textColor = .secondaryLabelColor
            popup.controlSize = .small
            popup.font = .systemFont(ofSize: 12)
            popup.setAccessibilityTitle(title)
            popup.setAccessibilityTitleUIElement(label)
            return grid.addRow(with: [label, popup])
        }
        fullRow(header)
        caption("Shields", separator: false)
        fullRow(count)
        _ = option("Ads & Trackers", adsPopUp)
        _ = option("Fingerprinting", fingerprintingPopUp)
        _ = option("Cookies", cookiesPopUp)
        let connectionSeparator = NSBox()
        connectionSeparator.boxType = .separator
        fullRow(connectionSeparator)
        grid.row(at: grid.numberOfRows - 1).topPadding = 4
        fullRow(connectionSection)
        caption("Permissions")
        mediaSection.orientation = .vertical
        mediaSection.alignment = .leading
        mediaSection.spacing = Layout.rowGap
        mediaOriginPopUp.setAccessibilityTitle("Camera and microphone site")
        mediaOriginPopUp.target = self
        mediaOriginPopUp.action = #selector(mediaOriginChanged(_:))
        mediaSection.addArrangedSubview(mediaOriginPopUp)
        for (title, popup, blockedLabel, settingsButton) in [
            ("Camera", cameraPopUp, cameraBlockedLabel, cameraSettingsButton),
            ("Microphone", microphonePopUp, microphoneBlockedLabel, microphoneSettingsButton)
        ] {
            popup.addItems(withTitles: MediaCaptureChoice.allCases.map(\.rawValue))
            popup.setAccessibilityTitle(title)
            popup.target = self
            popup.action = #selector(mediaChoiceChanged(_:))
            permissionRows.append(option(title, popup))
            blockedLabel.font = .systemFont(ofSize: 11)
            blockedLabel.textColor = .secondaryLabelColor
            settingsButton.target = self
            settingsButton.action = #selector(openMediaSystemSettings(_:))
            mediaSection.addArrangedSubview(blockedLabel)
            mediaSection.addArrangedSubview(settingsButton)
            blockedLabel.widthAnchor.constraint(lessThanOrEqualToConstant: Layout.width - 2 * Layout.gutter).isActive = true
        }
        muteCaptureButton.target = self
        muteCaptureButton.action = #selector(muteCapture(_:))
        stopCaptureButton.target = self
        stopCaptureButton.action = #selector(stopCapture(_:))
        muteCaptureButton.setAccessibilityLabel("Mute camera and microphone")
        stopCaptureButton.setAccessibilityLabel("Stop camera and microphone")
        mediaSection.addArrangedSubview(NSStackView(views: [muteCaptureButton, stopCaptureButton]))
        fullRow(mediaSection)
        caption("Appearance")
        darkModePopUp.addItems(withTitles: ["Default (Off)", "On", "Off"])
        darkModePopUp.target = self
        darkModePopUp.action = #selector(darkModeChoiceChanged(_:))
        darkModePopUp.setAccessibilityIdentifier("siteDarkModePicker")
        darkModePopUp.setAccessibilityTitle("Dark Mode")
        _ = option("Dark Mode", darkModePopUp)
        nativeDarkNote.font = .systemFont(ofSize: 11)
        nativeDarkNote.textColor = .secondaryLabelColor
        fullRow(nativeDarkNote)
        fullRow(settingsButton)
        grid.cell(for: settingsButton)?.xPlacement = .trailing
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .leading
        grid.yPlacement = .center

        root.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: root.topAnchor, constant: Layout.gutter),
            grid.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Layout.gutter),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Layout.gutter),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Layout.gutter),
            header.widthAnchor.constraint(equalTo: grid.widthAnchor),
            connectionSection.widthAnchor.constraint(equalTo: grid.widthAnchor),
            root.widthAnchor.constraint(equalToConstant: Layout.width),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        fill(adsPopUp, pairs: [("Standard", SiteShieldSettings.AdsLevel.standard), ("Aggressive", .aggressive)])
        fill(fingerprintingPopUp, pairs: [("Standard", SiteShieldSettings.Fingerprinting.standard), ("Off", .off)])
        fill(cookiesPopUp, pairs: [("Block cross-site trackers", SiteShieldSettings.CookieMode.thirdParty), ("Block all cookies", .all)])
        for popUp in [adsPopUp, fingerprintingPopUp, cookiesPopUp] {
            popUp.font = .systemFont(ofSize: 12)
            popUp.target = self
            popUp.action = #selector(optionChanged(_:))
        }
        refresh()
    }

    func popoverWillShow(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover else { return }
        popoverMotion.willShow(popover)
    }

    func popoverShouldClose(_ popover: NSPopover) -> Bool {
        popoverMotion.shouldClose(popover)
    }

    func popoverDidShow(_ notification: Notification) {
        guard !isShown else { return }
        isShown = true
        observationGeneration += 1
        // Read changes made during presentation before arming the live observer.
        refresh()
        trackPage()
    }

    func popoverDidClose(_ notification: Notification) {
        isShown = false
        popoverMotion.didClose()
        observationGeneration += 1
    }

    /// Live counter: re-reads the page count, loading state and the settings revision
    /// (a change made from another window, the menu, or a reload) whenever they move.
    private func trackPage() {
        guard isShown else { return }
        let generation = observationGeneration
        withObservationTracking {
            _ = session.cameraCaptureState
            _ = session.microphoneCaptureState
            _ = SiteMediaPermissions.shared.revision
            _ = SiteDarkMode.shared.revision
            _ = session.runtime?.websiteDarkMode?.state
            _ = session.connectionSecurity
            _ = session.serverTrust
            _ = session.blockedOnThisPage
            _ = session.committedURL
            _ = session.isPageLoading
            _ = ShieldSettingsRevisions.shared.updateCount
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.observationGeneration, self.isShown else { return }
                self.refresh()
                self.trackPage()
            }
        }
    }

    private var pageURL: URL? {
        guard let url = session.committedURL, SessionTab.isCommittedWebURL(url) else { return nil }
        return url
    }

    private func currentSettings() -> SiteShieldSettings? {
        guard let url = pageURL else { return nil }
        return SiteShields.resolved(for: url, context: session.browsingContext)
    }

    @objc private func showCertificate(_ sender: Any?) {
        guard let trust = session.serverTrust,
              let window = session.pageDialogWindow ?? session.webView?.window ?? view.window?.parent,
              window.attachedSheet == nil else { return }
        let panel = SFCertificateTrustPanel()
        certificatePanel = panel
        panel.beginSheet(for: window, modalDelegate: nil, didEnd: nil, contextInfo: nil,
                         trust: trust, message: "Site certificate")
    }

    private func refreshConnection() {
        let hidden = session.connectionSecurity == .none
        let secure = session.connectionSecurity == .secure
        let title = secure ? "Connection is secure" : "Connection is not secure"
        let detail = secure
            ? "Your connection to this site is encrypted."
            : "Information you send to this site may be exposed."
        var summary: String?
        if let trust = session.serverTrust,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
           let leaf = chain.first {
            summary = SecCertificateCopySubjectSummary(leaf) as String?
        }
        let certificate = summary.map { "Certificate: \($0)" } ?? ""
        if connectionSection.isHidden != hidden || connectionTitle.stringValue != title ||
            connectionDetail.stringValue != detail || certificateSummary.stringValue != certificate ||
            certificateButton.isHidden != (session.serverTrust == nil) {
            Motion.crossFadeContents(of: view, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        }
        connectionSection.isHidden = hidden
        optionsGrid.cell(for: connectionSection)?.row?.isHidden = hidden
        connectionTitle.stringValue = title
        connectionDetail.stringValue = detail
        certificateSummary.stringValue = certificate
        certificateSummary.isHidden = summary == nil
        certificateButton.isHidden = session.serverTrust == nil
    }

    func refresh() {
        Motion.crossFadeContents(of: view, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        refreshConnection()
        refreshMediaPermissions()
        refreshDarkMode()
        let settings = currentSettings()
        let page = settings != nil
        hostLabel.stringValue = settings?.host ?? "This Page"
        iconView.image = favicon ?? NSImage(
            systemSymbolName: "globe",
            accessibilityDescription: "Page"
        )
        if favicon == nil, let symbol = iconView.image {
            iconView.image = symbol.withSymbolConfiguration(
                NSImage.SymbolConfiguration(pointSize: Layout.icon, weight: .regular)
            )
        }
        shieldSwitch.isEnabled = page
        shieldSwitch.state = (settings?.shieldsEnabled ?? false) ? .on : .off
        let shieldsOn = page && (settings?.shieldsEnabled ?? false)
        for popUp in [adsPopUp, fingerprintingPopUp, cookiesPopUp] {
            popUp.isEnabled = shieldsOn
        }
        if let settings {
            select(adsPopUp, raw: settings.adsLevel.rawValue)
            select(fingerprintingPopUp, raw: settings.fingerprinting.rawValue)
            select(cookiesPopUp, raw: settings.cookies.rawValue)
        }
        // §3.11: the counter stays quiet while the page is still loading. A failed
        // provisional load restores the previous document, so it is not loading.
        let loading = page && session.isPageLoading
        let count = session.blockedOnThisPage
        let title: String
        let detail: String
        let showDetail = page && !loading && count > 0
        if showDetail {
            title = "\(count) blocked on this page"
            let requests = session.blockedRequestsOnThisPage
            let elements = session.hiddenElementsOnThisPage
            var parts: [String] = []
            if requests > 0 { parts.append("\(requests) request" + (requests == 1 ? "" : "s")) }
            if elements > 0 { parts.append("\(elements) element" + (elements == 1 ? "" : "s")) }
            detail = parts.joined(separator: " · ")
        } else {
            title = "Nothing blocked on this page yet"
            detail = ""
        }
        countLabel.stringValue = title
        countDetail.stringValue = detail
        countDetail.isHidden = !showDetail
    }

    private func refreshDarkMode() {
        Motion.crossFadeContents(of: view, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        let dark = session.runtime?.websiteDarkMode
        // Name the setting, not its resolved state: under Match Appearance a light Mac
        // read "Default (Off)" against the documented default.
        darkModePopUp.item(at: 0)?.title = "Default (\(BrowserAppearanceSettings.shared.websiteDarkMode.displayName))"
        let choice = pageURL.map { SiteDarkMode.shared.choice(host: $0.host ?? "", context: session.browsingContext) } ?? .default
        darkModePopUp.selectItem(at: choice == .default ? 0 : choice == .on ? 1 : 2)
        darkModePopUp.isEnabled = pageURL != nil
        nativeDarkNote.isHidden = dark?.state != "native"
        optionsGrid.cell(for: nativeDarkNote)?.row?.isHidden = nativeDarkNote.isHidden
    }

    /// Shared by the popover control and the hosted flow test.
    @objc func darkModeChoiceChanged(_ sender: NSPopUpButton) {
        guard let url = pageURL else { return }
        let choice: SiteDarkModeChoice = sender.indexOfSelectedItem == 1 ? .on : sender.indexOfSelectedItem == 2 ? .off : .default
        SiteDarkMode.shared.setChoice(choice, host: url.host ?? "", context: session.browsingContext)
        refreshDarkMode()
    }

    private func refreshMediaPermissions() {
        Motion.crossFadeContents(of: view, duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade)
        let selected = mediaOrigins.indices.contains(mediaOriginPopUp.indexOfSelectedItem)
            ? mediaOrigins[mediaOriginPopUp.indexOfSelectedItem] : nil
        var origins = pageURL.flatMap(MediaCaptureOrigin.init).map { [$0] } ?? []
        for origin in session.runtime?.mediaPermissions.requestedOrigins ?? [] where !origins.contains(origin) {
            origins.append(origin)
        }
        mediaOrigins = origins
        mediaOriginPopUp.removeAllItems()
        mediaOriginPopUp.addItems(withTitles: origins.map(\.key))
        if let selected, let index = origins.firstIndex(of: selected) { mediaOriginPopUp.selectItem(at: index) }
        mediaOriginPopUp.isHidden = origins.count < 2
        mediaSection.isHidden = origins.isEmpty && session.captureLabels.isEmpty
        optionsGrid.cell(for: mediaSection)?.row?.isHidden = mediaSection.isHidden
        let origin = origins.indices.contains(mediaOriginPopUp.indexOfSelectedItem) ? origins[mediaOriginPopUp.indexOfSelectedItem] : nil
        for (index, entry) in [
            (MediaCaptureDevice.camera, cameraPopUp, cameraBlockedLabel, cameraSettingsButton),
            (.microphone, microphonePopUp, microphoneBlockedLabel, microphoneSettingsButton)
        ].enumerated() {
            let (device, popup, blockedLabel, settingsButton) = entry
            let status = mediaAuthorization(device)
            let blocked = status == .denied || status == .restricted
            permissionRows[index].isHidden = blocked || mediaSection.isHidden
            blockedLabel.isHidden = !blocked
            settingsButton.isHidden = !blocked
            let choice = !session.isPrivate ? origin.map {
                SiteMediaPermissions.shared.store.choice(for: $0, device: device, profileID: session.browsingContext.profileID)
            } ?? .ask : .ask
            popup.selectItem(withTitle: choice.rawValue)
            popup.isEnabled = origin != nil && !session.isPrivate && !blocked
            popup.toolTip = session.isPrivate ? "Private windows always ask." : nil
        }
        let capturing = !session.captureLabels.isEmpty
        muteCaptureButton.isHidden = !capturing
        stopCaptureButton.isHidden = !capturing
        muteCaptureButton.isEnabled = session.cameraCaptureState == .active || session.microphoneCaptureState == .active
    }

    @objc private func openMediaSystemSettings(_ sender: NSButton) {
        let device = sender === cameraSettingsButton ? "Camera" : "Microphone"
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(device)") else { return }
        openMediaSettings(url)
    }

    @objc private func mediaOriginChanged(_ sender: NSPopUpButton) { refreshMediaPermissions() }

    @objc private func mediaChoiceChanged(_ sender: NSPopUpButton) {
        guard !session.isPrivate, mediaOrigins.indices.contains(mediaOriginPopUp.indexOfSelectedItem),
              let title = sender.titleOfSelectedItem, let choice = MediaCaptureChoice(rawValue: title) else { return }
        SiteMediaPermissions.shared.setChoice(choice, for: mediaOrigins[mediaOriginPopUp.indexOfSelectedItem],
            device: sender === cameraPopUp ? .camera : .microphone, profileID: session.browsingContext.profileID)
        if choice == .deny { session.setCaptureState(.none) }
        refreshMediaPermissions()
    }

    @objc private func muteCapture(_ sender: Any?) { session.setCaptureState(.muted) }
    @objc private func stopCapture(_ sender: Any?) { session.setCaptureState(.none) }

    @objc private func shieldToggled(_ sender: NSSwitch) {
        guard var settings = currentSettings() else { return }
        settings.shieldsEnabled = sender.state == .on
        settings.updated = Date()
        SiteShields.setShields(settings, forHost: settings.host, context: session.browsingContext)
        refresh()
    }

    @objc private func optionChanged(_ sender: NSPopUpButton) {
        guard var settings = currentSettings() else { return }
        guard let raw = sender.selectedItem?.representedObject as? String else { return }
        switch sender {
        case adsPopUp:
            guard let level = SiteShieldSettings.AdsLevel(rawValue: raw) else { return }
            settings.adsLevel = level
        case fingerprintingPopUp:
            guard let mode = SiteShieldSettings.Fingerprinting(rawValue: raw) else { return }
            settings.fingerprinting = mode
        case cookiesPopUp:
            guard let mode = SiteShieldSettings.CookieMode(rawValue: raw) else { return }
            settings.cookies = mode
        default:
            return
        }
        settings.updated = Date()
        SiteShields.setShields(settings, forHost: settings.host, context: session.browsingContext)
        refresh()
    }

    @objc private func openShieldsSettings(_ sender: Any?) {
        view.window?.performClose(nil)
        openSettings()
    }

    private func fill<T: RawRepresentable>(_ popUp: NSPopUpButton, pairs: [(String, T)]) where T.RawValue == String {
        popUp.removeAllItems()
        for (title, value) in pairs {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.representedObject = value.rawValue
            popUp.menu?.addItem(item)
        }
    }

    private func select(_ popUp: NSPopUpButton, raw: String) {
        if let item = popUp.itemArray.first(where: { ($0.representedObject as? String) == raw }) {
            popUp.select(item)
        }
    }
}

/// Native popovers keep AppKit's full-motion presentation. Reduced explicitly
/// fades the content before allowing a transient or programmatic dismissal.
@MainActor
final class PanelPopoverMotion {
    private var generation = MotionGeneration()
    private var closing = false
    private var allowsClose = false

    func willShow(_ popover: NSPopover) {
        _ = generation.next()
        closing = false
        allowsClose = false
        popover.animates = !Motion.reduceMotion
        guard let content = popover.contentViewController?.view else { return }
        content.wantsLayer = true
        guard let layer = content.layer else { return }
        layer.removeAnimation(forKey: "opacity")
        layer.opacity = Motion.reduceMotion ? 0 : 1
        if Motion.reduceMotion { Motion.fade(layer, to: 1, duration: Motion.reduced) }
    }

    func shouldClose(_ popover: NSPopover) -> Bool {
        guard !allowsClose, Motion.reduceMotion,
              let content = popover.contentViewController?.view,
              Motion.crossFades(content), let layer = content.layer else { return true }
        guard !closing else { return false }
        closing = true
        let token = generation.next()
        Motion.fade(layer, to: 0, duration: Motion.reduced) { [weak self, weak popover] in
            guard let self, let popover, self.generation.isCurrent(token) else { return }
            self.allowsClose = true
            popover.performClose(nil)
        }
        return false
    }

    func didClose() {
        _ = generation.next()
        closing = false
        allowsClose = false
    }
}
