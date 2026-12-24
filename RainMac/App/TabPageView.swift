// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SecurityInterface
import SwiftUI

/// The selected tab's page: the web view, or the start, crash, and protection overlays.
struct TabPageView: View {
    @Bindable var session: BrowserSession
    var startPage: StartPageModel

    var body: some View {
        ZStack {
            if let webView = session.webView {
                WebHost(webView: webView, isConcealed: session.failedLoad != nil)
                    .id(ObjectIdentifier(webView))
                    .opacity(Self.showsWebView(session) ? 1 : 0)
            }
            PageRecovery(session: session, showsStartPage: true, startPage: startPage)
            if session.floatingVideo != nil {
                // The panel holds the web view meanwhile; its host here stays mounted, empty,
                // and takes the view back on return (V1 decisions).
                FloatingPlaceholder(session: session)
            }
        }
        .animation(.easeInOut(duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade), value: session.showingPage)
        .animation(.easeInOut(duration: Motion.reduceMotion ? Motion.reduced : Motion.crossFade), value: session.pageDrawn)
    }

    /// The web view shows once a page is meant to show and a fresh web view has drawn it:
    /// before that the card's own ground shows, never WebKit's blank white (a tab waking from
    /// sleep, or a load that fails before Rain's error page appears).
    static func showsWebView(_ session: BrowserSession) -> Bool {
        session.showingPage && session.pageDrawn && session.protectionError == nil && session.failedLoad == nil
    }
}

/// Confirmation, failure, and Retry for a page. The tab and the link preview share this view.
/// A preview passes `showsStartPage: false` so an in-flight load is not the start page.
struct PageRecovery: View {
    @Bindable var session: BrowserSession
    var showsStartPage = false
    var startPage: StartPageModel? = nil

    private var recoveryState: String {
        if session.protectionError != nil { return "protection" }
        if session.pageCrashed { return "crash" }
        if session.failedLoad != nil { return "failure" }
        if session.presentsUnloadedSpace && !session.showingPage { return "unloaded" }
        return session.showingPage ? "page" : "start"
    }

    private var fadeDuration: TimeInterval {
        let reduced = Motion.reduceMotion
        return reduced ? Motion.reduced : Motion.crossFade
    }

    var body: some View {
        ZStack {
            if let protectionError = session.protectionError {
                ProtectionFailure(message: protectionError) {
                    session.retryProtection()
                }
            } else if session.pageCrashed {
                ContentCrash {
                    session.reload()
                }
            } else if let failure = session.failedLoad {
                LoadFailurePage(session: session, failure: failure)
            } else if session.presentsUnloadedSpace && !session.showingPage {
                UnloadedSpacePage()
            } else if showsStartPage, let startPage, !session.showingPage {
                if startPage.newTabStyle == .startPage {
                    StartPageView(model: startPage, sessionID: session.id)
                } else {
                    // The address field rests over this page (`AddressOverlayView`).
                    AddressFieldPage(isPrivate: startPage.isPrivate, model: startPage, sessionID: session.id)
                }
            }
            if let loadError = session.loadError, session.showingPage, !session.pageCrashed, session.failedLoad == nil {
                LoadErrorBanner(message: loadError) { session.loadError = nil }
            }
        }
        .animation(.easeInOut(duration: fadeDuration), value: recoveryState)
        .animation(.easeInOut(duration: fadeDuration), value: session.loadError)
        .alert(
            "Open this link outside Rain?",
            isPresented: externalPresented,
            presenting: session.externalURL
        ) { url in
            Button("Cancel", role: .cancel) { session.externalURL = nil }
            Button("Open") { session.openConfirmedExternal(url) }
        } message: { url in
            Text(url.absoluteString)
        }
    }

    private var externalPresented: Binding<Bool> {
        Binding(
            get: { session.externalURL != nil },
            set: { if !$0 { session.externalURL = nil } }
        )
    }
}

private struct LoadErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        VStack {
            HStack {
                Text(message)
                    .font(.system(size: 13))
                    .accessibilityIdentifier("loadError")
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 11)) }
                    .buttonStyle(.plain)
                    .frame(width: 22, height: 22)
                    .accessibilityLabel("Dismiss")
            }
            .padding(10)
            .background(.bar)
            Spacer()
        }
    }
}

/// Shared visual hierarchy for start, crash, protection, and navigation recovery.
private struct RecoveryPage<Action: View>: View {
    let symbol: String
    let title: String
    let message: String
    var titleIdentifier = ""
    var messageIdentifier = ""
    @ViewBuilder var action: () -> Action

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
            VStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityIdentifier(titleIdentifier)
                if messageIdentifier == "unloadedSpace" {
                    UnloadedSpaceLabel().frame(maxWidth: 460, minHeight: 18)
                } else {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                        .accessibilityIdentifier(messageIdentifier)
                }
            }
            action()
                .buttonStyle(.borderedProminent)
        }
        .padding(48)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: ChromeTokens.Arc.pageGroundColor))
    }
}

/// The tab while its video floats: Return Video to Tab, or Close Video (mac-floating-videos).
/// A click anywhere on the card returns the video too.
struct FloatingPlaceholder: View {
    let session: BrowserSession

    var body: some View {
        RecoveryPage(symbol: "pip", title: "This tab's video is floating",
                     message: "Return it to the tab to see the page.", titleIdentifier: "floatingVideo.placeholder") {
            // No default button: a split can show two of these at once.
            HStack(spacing: 12) {
                Button("Close Video") { FloatingVideos.shared.closeVideo(session) }
                    .buttonStyle(.bordered)
                Button("Return Video to Tab") { FloatingVideos.shared.returnVideo(session, revealing: true) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { FloatingVideos.shared.returnVideo(session, revealing: true) }
    }
}

private struct UnloadedSpacePage: View {
    var body: some View {
        RecoveryPage(symbol: "moon.zzz", title: "This session is asleep", message: "Select a tab to wake it.", messageIdentifier: "unloadedSpace") { EmptyView() }
            .accessibilityLabel("This session is asleep. Select a tab to wake it.")
    }
}

/// Keep the real AppKit placeholder identifier used by the page's accessibility walker.
private struct UnloadedSpaceLabel: NSViewRepresentable {
    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "Select a tab to wake it.")
        field.alignment = .center
        field.font = .systemFont(ofSize: 13)
        field.textColor = .secondaryLabelColor
        field.identifier = NSUserInterfaceItemIdentifier("unloadedSpace")
        field.setAccessibilityIdentifier("unloadedSpace")
        field.setAccessibilityLabel("This session is asleep. Select a tab to wake it.")
        return field
    }
    func updateNSView(_ field: NSTextField, context: Context) {}
}

private struct ProtectionFailure: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        RecoveryPage(symbol: "drop.fill", title: "Protection didn't start", message: message) {
            Button("Retry", action: retry).keyboardShortcut(.defaultAction)
        }
        .accessibilityIdentifier("protectionError")
    }
}

private struct ContentCrash: View {
    let reload: () -> Void

    var body: some View {
        RecoveryPage(symbol: "exclamationmark.triangle", title: "This page stopped responding", message: "Reload to try again.") {
            Button("Reload", action: reload).keyboardShortcut(.defaultAction)
        }
        .accessibilityIdentifier("contentCrash")
    }
}

private struct LoadFailurePage: View {
    let session: BrowserSession
    let failure: PageLoadFailure

    var body: some View {
        GeometryReader { proxy in
            RecoveryPage(symbol: failure.certificate == nil ? "wifi.exclamationmark" : "lock.slash",
                         title: failure.title, message: message,
                         titleIdentifier: "loadFailureTitle", messageIdentifier: "loadFailureHost") {
                // A narrower pane drops the caps so no title is cut (`mac-controls` D6h; the
                // tooltips still name the keys), and a narrow one stacks the buttons.
                LoadFailureActions(session: session,
                                   offersCertificateChoices: session.canVisitDespiteCertificate,
                                   offersAlwaysVisit: session.canAlwaysVisitDespiteCertificate,
                                   hidesKeys: proxy.size.width < Self.widthForKeys && proxy.size.width >= Self.widthForRow,
                                   stacked: proxy.size.width < Self.widthForRow)
                    .fixedSize()
            }
        }
        .accessibilityIdentifier("loadFailurePage")
    }

    /// Four buttons with caps, and without them, inside the page's 48 pt padding.
    private static let widthForKeys: CGFloat = 660
    private static let widthForRow: CGFloat = 520

    private var message: String {
        guard session.failedCertificateChanged else { return failure.message }
        return failure.message + "\n\nThis website's certificate has changed since you chose Always Visit."
    }
}

@MainActor
private enum CertificateSheet {
    private static var panel: SFCertificateTrustPanel?

    static func show(_ trust: SecTrust, for session: BrowserSession) {
        guard let window = session.pageDialogWindow ?? session.webView?.window, window.attachedSheet == nil else { return }
        let panel = SFCertificateTrustPanel()
        self.panel = panel
        panel.beginSheet(for: window, modalDelegate: nil, didEnd: nil, contextInfo: nil,
                         trust: trust, message: "Site certificate")
    }
}

/// A failed load's actions, in Rain's bar buttons with their keys (mac-certificate-remember,
/// `mac-controls` D4 to D6): Retry ↩ and, on a certificate warning, Show Certificate ⌥C,
/// Visit Anyway ⌥V and Always Visit ⌥A. Retry is the primary and the only default action.
private struct LoadFailureActions: NSViewRepresentable {
    let session: BrowserSession
    let offersCertificateChoices: Bool
    let offersAlwaysVisit: Bool
    let hidesKeys: Bool
    let stacked: Bool

    func makeNSView(context: Context) -> LoadFailureActionRow {
        let row = LoadFailureActionRow()
        row.session = session
        session.failedLoadRetryButton = row.retry
        session.failedLoadActionRow = row
        return row
    }

    func updateNSView(_ row: LoadFailureActionRow, context: Context) {
        row.session = session
        session.failedLoadRetryButton = row.retry
        session.failedLoadActionRow = row
        row.show(certificateChoices: offersCertificateChoices, alwaysVisit: offersAlwaysVisit, hidesKeys: hidesKeys,
                 stacked: stacked && offersCertificateChoices)
        row.setSelected(session.isSelectedPagePane)
    }
}

/// The row's Retry is a native responder, so recovery focus works with Full Keyboard Access
/// off too; `BrowserSession` keeps it weakly as its focus seam.
final class LoadFailureActionRow: NSView {
    weak var session: BrowserSession?
    let retry = ChromeBarButton(title: "Retry", key: "↩")
    private let showCertificate = ChromeBarButton(title: SurfaceKeys.showCertificate.title, key: SurfaceKeys.showCertificate.glyphs)
    private let visit = ChromeBarButton(title: SurfaceKeys.visitAnyway.title, key: SurfaceKeys.visitAnyway.glyphs)
    private let always = ChromeBarButton(title: SurfaceKeys.alwaysVisit.title, key: SurfaceKeys.alwaysVisit.glyphs)
    private let stack = NSStackView()
    private var selected = false
    private var needsRecoveryFocus = true

    init() {
        super.init(frame: .zero)
        let buttons: [(ChromeBarButton, Selector, String, String)] = [
            (retry, #selector(retryTapped), "retryFailedLoad", "Retry (↩)"),
            (showCertificate, #selector(showCertificateTapped), "showFailedCertificate", SurfaceKeys.showCertificate.tooltip),
            (visit, #selector(visitTapped), "visitDespiteCertificate", SurfaceKeys.visitAnyway.tooltip),
            (always, #selector(alwaysTapped), "alwaysVisitDespiteCertificate", SurfaceKeys.alwaysVisit.tooltip),
        ]
        for (button, action, id, tooltip) in buttons {
            button.target = self
            button.action = action
            button.toolTip = tooltip
            button.takesKeyboardFocus = true
            button.identifier = NSUserInterfaceItemIdentifier(id)
            button.setAccessibilityIdentifier(id)
        }
        retry.isPrimary = true
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = ChromeTokens.Control.gap
        stack.setViews(buttons.map(\.0), in: .leading)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        show(certificateChoices: false, alwaysVisit: false, hidesKeys: false, stacked: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("LoadFailureActionRow is created in code") }

    override var intrinsicContentSize: NSSize { stack.fittingSize }

    func show(certificateChoices: Bool, alwaysVisit: Bool, hidesKeys: Bool, stacked: Bool) {
        let hidden: [(ChromeBarButton, Bool)] = [(showCertificate, !certificateChoices), (visit, !certificateChoices),
                                                 (always, !alwaysVisit)]
        var changed = false
        for (button, isHidden) in hidden where button.isHidden != isHidden {
            button.isHidden = isHidden
            changed = true
        }
        let dropsKeys = hidesKeys && certificateChoices
        for button in [retry, showCertificate, visit, always] where button.hidesKey != dropsKeys {
            button.hidesKey = dropsKeys
            changed = true
        }
        let orientation: NSUserInterfaceLayoutOrientation = stacked ? .vertical : .horizontal
        if stack.orientation != orientation {
            stack.orientation = orientation
            stack.alignment = stacked ? .centerX : .centerY
            changed = true
        }
        if changed { invalidateIntrinsicContentSize() }
    }

    func setSelected(_ value: Bool) {
        if value != selected {
            needsRecoveryFocus = true
            if value { session?.noteFailedLoadShown() }
        }
        selected = value
        // Return is Retry for the selected pane only: a split can show two warnings.
        retry.keyEquivalent = value ? "\r" : ""
        scheduleRecoveryFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { session?.noteFailedLoadShown() }
        scheduleRecoveryFocus()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) {
            // Keep the next document eligible for focus, rather than leaving a
            // removed control or an arbitrary hosting view as first responder.
            window.makeFirstResponder(nil)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func scheduleRecoveryFocus() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.selected, self.needsRecoveryFocus, self.window != nil,
                  self.session?.isSelectedPagePane == true, self.session?.failedLoad != nil else { return }
            self.session?.focusFailedLoadRetry()
            self.needsRecoveryFocus = false
        }
    }

    @objc private func retryTapped() {
        // A click restores through the native focus seam too, so the committed page
        // receives focus after recovery.
        session?.focusFailedLoadRetry()
        session?.reload()
    }

    @objc private func showCertificateTapped() { session?.showFailedCertificate() }
    // As Retry does: through the focus seam, so the page that loads gets the keyboard.
    @objc private func visitTapped() {
        session?.focusFailedLoadRetry()
        session?.visitDespiteCertificate()
    }

    @objc private func alwaysTapped() {
        session?.focusFailedLoadRetry()
        session?.alwaysVisitDespiteCertificate()
    }
}

extension BrowserSession {
    /// The system's certificate sheet for the failed load's certificate.
    func showFailedCertificate() {
        guard canVisitDespiteCertificate, let certificate = failedLoad?.certificate else { return }
        CertificateSheet.show(certificate.trust, for: self)
    }
}

/// A blank New Tab in the Address Field style: the card's ground, with the window's address
/// field resting over it.
struct AddressFieldPage: View {
    var isPrivate: Bool
    /// The live page's model. With it, a new user's Welcome card stands under the field until
    /// it is done or dismissed (`mac-first-run`); the overview's picture
    /// passes none.
    var model: StartPageModel? = nil
    var sessionID: UUID? = nil

    /// Only the pane that holds the resting field shows the card: a split's other blank pane
    /// has no field to stand it under. Once dismissed, nothing is mounted for it.
    private var showsWelcome: Bool {
        guard let model, !isPrivate, !model.settings.getStartedDismissed else { return false }
        guard let sessionID, let current = model.activeSessionID else { return true }
        return sessionID == current
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color(nsColor: ChromeTokens.Arc.cardGround.dynamic)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement()
                .accessibilityIdentifier(isPrivate ? "privateAddressFieldPage" : "addressFieldPage")
                .accessibilityLabel(isPrivate ? "New Private Tab" : "New Tab")
            if let model, showsWelcome {
                AddressFieldWelcome(model: model)
            }
        }
    }
}

/// The Welcome card in the Address Field style: centred under the resting field.
private struct AddressFieldWelcome: View {
    var model: StartPageModel
    /// From the field's bottom edge to the card.
    private let gap: CGFloat = 28

    var body: some View {
        GeometryReader { geometry in
            let field = AddressOverlayView.fieldFrame(in: CGRect(origin: .zero, size: geometry.size), docked: false, flipped: true)
            // In a short window the card scrolls under the field and is never cut off.
            ScrollView {
                StartPageWelcome(model: model)
                    .padding(.horizontal, NewTabTokens.narrowSide)
                    .padding(.bottom, NewTabTokens.narrowSide)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, field.maxY + gap)
        }
    }
}
