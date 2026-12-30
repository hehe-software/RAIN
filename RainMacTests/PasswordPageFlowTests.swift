// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

@MainActor
final class PasswordPageFlowTests: XCTestCase {
    /// `mac-controls` D6i: the suggestions under a page's field, chosen while the field keeps the
    /// keyboard. Return with nothing chosen goes on to the page. From nothing ↑ picks the last row
    /// and ↓ the first, and they wrap; the strong-password line isn't a row; the pointer moves the
    /// one choice; only the chosen row is selected (and shows ↩), and Return presses it.
    func testSuggestionListChoosesWithTheArrowKeysAndThePointer() throws {
        var pressed: [String] = []
        let list = PasswordChoiceList([
            .login("first-user", site: "example.com") { pressed.append("first") },
            .strongPassword(preview: "Xk3q-preview") { pressed.append("strong") },
            .choice("Passwords…") { pressed.append("settings") },
        ])
        XCTAssertFalse(list.pressChoice(), "nothing chosen: Return goes to the page")
        XCTAssertEqual(pressed, [])
        XCTAssertEqual(list.moveChoice(by: -1), 2, "↑ from nothing picks the last row")
        XCTAssertEqual(list.moveChoice(by: 1), 0, "↓ wraps to the first")
        XCTAssertEqual(list.moveChoice(by: 1), 1)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
                                                     windowNumber: 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        list.choices[0].mouseEntered(with: event)
        XCTAssertEqual(list.chosen, 0, "the pointer moves the one choice")
        XCTAssertEqual(list.choices.map(\.isChosen), [true, false, false])
        XCTAssertEqual(list.choices.map { $0.isAccessibilitySelected() }, [true, false, false])
        XCTAssertTrue(list.pressChoice())
        XCTAssertEqual(pressed, ["first"])

        // Many logins: seven fit
        // whole, and more scroll in a list shorter than eight logins and Passwords…. ↑ ↓ bring
        // the chosen login into view, and a login the person scrolls away stops being chosen,
        // so Return can't press it.
        func logins(_ count: Int) -> [PasswordChoiceList.Item] {
            (1...count).map { .login("user\($0)@example.com", site: "example.com", {}) } + [.choice("Passwords…", {})]
        }
        XCTAssertNil(PasswordChoiceList(logins(7)).loginScroll, "seven logins fit whole")
        let many = PasswordChoiceList(logins(11), width: 320)
        let scroll = try XCTUnwrap(many.loginScroll, "eleven logins must scroll")
        XCTAssertLessThan(many.frame.height, 8 * PasswordChoiceList.loginRow + ChromeTokens.Control.listRow)
        func inView(_ index: Int) -> Bool { scroll.contentView.documentVisibleRect.contains(NSPoint(x: 1, y: many.choices[index].frame.midY)) }
        XCTAssertEqual(many.moveChoice(by: -1), 11, "↑ from nothing picks Passwords…")
        XCTAssertEqual(many.moveChoice(by: -1), 10)
        XCTAssertTrue(inView(10), "the chosen login is out of view")
        XCTAssertEqual(many.moveChoice(by: 1), 11)
        XCTAssertEqual(many.moveChoice(by: 1), 0, "↓ from Passwords… wraps to the first login")
        XCTAssertTrue(inView(0))
        let column = try XCTUnwrap(scroll.documentView)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: column.frame.height - scroll.contentView.bounds.height))
        XCTAssertFalse(inView(0))
        XCTAssertNil(many.chosen, "a login scrolled out of view stayed chosen")
        XCTAssertFalse(many.pressChoice())
    }

    /// A login is offered on every host of its site,
    /// exact matches first, but never across user sites that share a public suffix, across
    /// schemes or ports, between IP addresses, or by guess when the suffix list is missing.
    func testSameSiteLoginsAreOfferedExactFirstButNeverAcrossUserSites() throws {
        func origin(_ text: String) throws -> LoginOrigin { try XCTUnwrap(LoginOrigin(url: try XCTUnwrap(URL(string: text)))) }
        func login(_ text: String, _ user: String) throws -> LoginSummary {
            LoginSummary(id: LoginID(rawValue: text + "|" + user), origin: try origin(text), username: user, created: nil, modified: nil)
        }
        XCTAssertTrue(SiteIdentity.hasSuffixList)
        let saved = [
            try login("https://www.amazon.com", "www-user"), try login("https://signin.amazon.com", "z-exact"),
            try login("https://signin.amazon.com", "a-exact"), try login("https://amazon.co.uk", "uk"),
            try login("https://signin.amazon.com", "b-exact"), try login("https://signin.amazon.com", "B-exact"),
            try login("http://signin.amazon.com", "insecure"), try login("https://signin.amazon.com:8443", "port"),
            try login("https://alice.github.io", "alice"), try login("https://10.0.0.1", "ip"),
        ]
        let page = try origin("https://signin.amazon.com")
        // Without regard to case, so two logins differing only in it sit together.
        XCTAssertEqual(PasswordPageController.offered(saved, for: page).map(\.username), ["a-exact", "B-exact", "b-exact", "z-exact", "www-user"])
        XCTAssertEqual(PasswordPageController.offered(saved, for: try origin("https://bob.github.io")).map(\.username), [])
        XCTAssertEqual(PasswordPageController.offered(saved, for: try origin("https://10.0.0.2")).map(\.username), [])
        XCTAssertEqual(PasswordPageController.offered(saved, for: page, suffixListLoaded: false).map(\.username), ["a-exact", "B-exact", "b-exact", "z-exact"])
        XCTAssertFalse(try origin("https://www.amazon.com").canFillSameSite(try origin("http://www.amazon.com")))
        // The username a password step holds (page data) leads its own group only.
        XCTAssertEqual(PasswordPageController.offered(saved, for: page, held: "z-exact").map(\.username), ["z-exact", "a-exact", "B-exact", "b-exact", "www-user"])
        XCTAssertEqual(PasswordPageController.offered(saved, for: page, held: "www-user").map(\.username), ["a-exact", "B-exact", "b-exact", "z-exact", "www-user"])
    }

    /// Google's "Welcome" password step offered nothing. Its markup as far as
    /// it can be seen without an account (the email step measured live, the password step from
    /// a screenshot): no form, Next as a plain button, the address only as text in a
    /// chip, and perhaps a username input kept for password managers, hidden one of several
    /// ways. Loaded as accounts.google.com, so the real origin and same-site rules apply: logins
    /// saved for it and for google.com are offered, one saved for gmail.com isn't.
    func testGooglesPasswordStepOffersTheSitesLogins() async throws {
        executionTimeAllowance = 90
        let oldStore = RainPasswords.store
        let oldNever = RainPasswords.neverSave
        let oldAuth = RainPasswords.authenticator
        defer { RainPasswords.useForTesting(store: oldStore, neverSave: oldNever, authenticator: oldAuth) }
        let store = InMemoryCredentialStore()
        RainPasswords.useForTesting(store: store, neverSave: PageNeverSaveList(), authenticator: StubLoginAuthenticator(result: true))
        for (site, user) in [("https://accounts.google.com", "exact@example.com"), ("google.com", "bare@example.com"),
                             ("gmail.com", "other-site@example.com")] {
            _ = try await store.save(NewLogin(origin: try XCTUnwrap(LoginOrigin(imported: site)), username: user, password: "fixture-password"))
        }
        let configuration = BrowserRuntime.makeWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        let page = PasswordPageController(webView: view, isPrivate: false)
        let observer = PasswordFlowNavigationObserver(page)
        view.navigationDelegate = observer
        BrowserScripts.installPasswords(on: configuration.userContentController, handler: page)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        // On screen, so WebKit runs the sliding variant's animation.
        window.orderFront(nil)
        defer {
            withExtendedLifetime(observer) {}
            window.orderOut(nil)
            window.close()
            page.close()
            view.stopLoading()
            configuration.userContentController.removeScriptMessageHandler(forName: "rainPasswords", contentWorld: BrowserScripts.passwordsWorld)
        }
        let username = #"<input type="email" name="identifier" autocomplete="username" value="bare@example.com" tabindex="-1""#
        let hiddenUsernames = [
            "none": "",
            "hidden": username + " hidden>",
            "aria-hidden": username + #" aria-hidden="true" style="position:absolute;width:0;height:0;border:0;padding:0">"#,
            "off-screen": username + #" style="position:absolute;left:-10000px;top:0">"#,
            "transparent": username + #" style="position:absolute;opacity:0;width:1px;height:1px">"#,
            // A shown username that slides in after the password: the whole login, once it's there.
            "sliding in": #"<style>@keyframes slide { from { transform: translateX(-3000px) } to { transform: none } }</style>"#
                + #"<div id="slide" style="animation: slide 0.8s"><input type="email" name="identifier" autocomplete="username"></div>"#
                + "<script>setTimeout(() => { document.getElementById('slide').style.animation = 'none' }, 800)</script>",
        ]
        var offered: [String: String] = [:]
        var previous: String?
        for (variant, hidden) in hiddenUsernames {
            let html = """
            <h1>Welcome</h1><div id="chip"><span>bare@example.com</span></div>
            <div>\(hidden)<input type="password" id="pw" name="Passwd" autocomplete="current-password" style="width:300px">
            <label><input type="checkbox"> Show password</label></div>
            <button type="button">Try another way</button><button type="button">Next</button>
            <script>document.getElementById('pw').focus()</script>
            """
            let url = try XCTUnwrap(URL(string: "https://accounts.google.com/v3/signin/challenge/pwd?variant=\(variant.replacingOccurrences(of: " ", with: "-"))"))
            view.loadSimulatedRequest(URLRequest(url: url), responseHTML: html)
            try await eventuallyAsync {
                (try? await view.evaluateJavaScript("location.search === '?variant=\(variant.replacingOccurrences(of: " ", with: "-"))' && document.readyState === 'complete'")) as? Bool == true
            }
            // Google focuses the field itself, and the script looks again for up to 4 s. Only an
            // offer from this variant's own document counts.
            func fresh() -> PasswordPageController.Focus? { page.focus.flatMap { $0.documentID == previous ? nil : $0 } }
            for _ in 0..<170 where fresh() == nil || page.suggestions.isEmpty {
                try await Task.sleep(for: .milliseconds(30))
            }
            offered[variant] = fresh().map { "\($0.step ?? "login"): " + page.suggestions.map(\.username).joined(separator: ", ") } ?? "nothing"
            previous = page.focus?.documentID ?? previous
        }
        let logins = "exact@example.com, bare@example.com"
        XCTAssertEqual(offered, hiddenUsernames.mapValues { _ in "password: " + logins }.merging(["sliding in": "login: " + logins]) { $1 })

        // Chosen there, a login fills the password only, past the username kept off-screen.
        let fillURL = try XCTUnwrap(URL(string: "https://accounts.google.com/v3/signin/challenge/pwd?fill"))
        view.loadSimulatedRequest(URLRequest(url: fillURL), responseHTML: """
        <div>\(try XCTUnwrap(hiddenUsernames["off-screen"]))<input type="password" id="pw" name="Passwd" autocomplete="current-password"></div>
        <script>document.getElementById('pw').focus()</script>
        """)
        try await eventuallyAsync {
            (try? await view.evaluateJavaScript("location.search === '?fill' && document.readyState === 'complete'")) as? Bool == true
        }
        try await eventually { page.focus.map { $0.documentID != previous && $0.step == "password" } == true && page.suggestions.count == 2 }
        await page.choose(page.suggestions[0])
        try await eventuallyAsync {
            (try? await view.evaluateJavaScript("document.getElementById('pw').value === 'fixture-password' && document.querySelector('[name=identifier]').value === 'bare@example.com'")) as? Bool == true
        }
    }

    /// Rain offers to save on Google-style sign-ins, until Rain fills from
    /// Apple Passwords. The address on one page, the password on the next, each sent with a plain
    /// Next button or Enter and no form. Save Password comes only after the sign-in went through
    /// (the page left, here for another site), with the address carried over in the same tab
    /// or kept by the page; then both steps offer the login. Nothing is offered for a wrong
    /// password, a secondary button or a link, another site, a new password, another tab or a
    /// private window, or a login already saved.
    func testMultiStepSignInIsOfferedToSaveOnlyOnceItGoesThrough() async throws {
        executionTimeAllowance = 180
        let oldStore = RainPasswords.store
        let oldNever = RainPasswords.neverSave
        let oldAuth = RainPasswords.authenticator
        defer { RainPasswords.useForTesting(store: oldStore, neverSave: oldNever, authenticator: oldAuth) }
        let store = InMemoryCredentialStore()
        RainPasswords.useForTesting(store: store, neverSave: PageNeverSaveList(), authenticator: StubLoginAuthenticator(result: true))
        let site = try PlaylistFixtureServer()
        let other = try PlaylistFixtureServer()
        defer { site.stop(); other.stop() }
        // Google's email step, measured: its main button is filled, its others are text buttons.
        // The password step is assumed alike. Try another way is a <button> with no type, which
        // outside a form is a submit button, and the text buttons shade under the pointer.
        let styles = """
        <style>.main{background:#1a73e8;color:white;border:0;padding:8px 20px}
        .text{background:transparent;color:#1a73e8;border:0;padding:8px 20px}
        .text:hover,.text:active{background:rgba(26,115,232,.08)}</style>
        """
        // Next answers by the password typed: "wrong-password" marks the field invalid, as
        // Google's is assumed to; "quiet-wrong" shows an error without marking it; "spa-wrong"
        // draws a new empty field; "spa-right" hides the field for a next step on the same page.
        // Any other goes on to another site.
        func stepMarkup(kept: String = "") -> String {
            """
            <div id="chip">step@example.com</div>\(kept)
            <input id="pw" type="password" name="Passwd" autocomplete="current-password" style="width:260px">
            <label><input type="checkbox"> Show password</label>
            <a id="help" href="/help">Help</a>
            <button id="other" class="text" onclick="location.href='/selection'">Try another way</button>
            <button type="button" id="next" class="main" onclick="next()">Next</button>
            """
        }
        func stepScript(_ port: UInt16) -> String {
            """
            <script>
            function next() {
              const p = document.getElementById('pw');
              if (p.value === 'wrong-password') p.setAttribute('aria-invalid', 'true');
              else if (p.value === 'quiet-wrong') document.getElementById('chip').after('Wrong password');
              else if (p.value === 'spa-wrong') p.replaceWith(p.cloneNode());
              else if (p.value === 'spa-right') { p.hidden = true; document.getElementById('chip').textContent = 'Verify it is you'; }
              else location.href = 'http://localhost:\(port)/welcome';
            }
            document.addEventListener('keydown', e => { if (e.key === 'Enter' && e.target.id === 'pw') next(); });
            </script>
            """
        }
        func passwordStep(_ port: UInt16, kept: String = "") -> String { styles + stepMarkup(kept: kept) + stepScript(port) }
        let email = """
        <input id="email" type="email" name="identifier" autocomplete="username webauthn" style="width:260px">
        <button type="button" id="create" class="text">Create account</button>
        """
        site.setRoutes([
            "/email": styles + email + #"<button type="button" id="next" class="main" onclick="location.href='/password'">Next</button>"#,
            // The password step drawn in the same document, as a single-page sign-in does.
            "/email-inline": styles + email + """
            <button type="button" id="next" class="main" onclick="document.body.replaceChildren(document.getElementById('step').content.cloneNode(true))">Next</button>
            <template id="step">\(stepMarkup())</template>\(stepScript(site.port))
            """,
            "/password": passwordStep(site.port),
            "/password-kept": passwordStep(site.port, kept: #"<input type="email" name="identifier" autocomplete="username" value="kept@example.com" hidden>"#),
            "/new-password": styles + """
            <input id="pw" type="password" autocomplete="new-password"><button type="button" id="next" class="main" onclick="location.href='/welcome'">Next</button>
            """,
            "/welcome": "<p>Signed in</p>", "/selection": "<p>Choose how to sign in</p>", "/help": "<p>Help</p>",
        ])
        other.setRoutes(["/password": passwordStep(other.port), "/welcome": "<p>Signed in</p>"])

        var observers: [PasswordFlowNavigationObserver] = []
        var windows: [NSWindow] = []
        var pages: [(WKWebView, PasswordPageController)] = []
        func make(private privateMode: Bool = false) -> (WKWebView, PasswordPageController) {
            let configuration = BrowserRuntime.makeWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            let page = PasswordPageController(webView: view, isPrivate: privateMode)
            let observer = PasswordFlowNavigationObserver(page)
            observers.append(observer)
            view.navigationDelegate = observer
            BrowserScripts.installPasswords(on: configuration.userContentController, handler: page)
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            windows.append(window)
            pages.append((view, page))
            return (view, page)
        }
        defer {
            withExtendedLifetime(observers) {}
            for window in windows { window.orderOut(nil); window.close() }
            for (view, page) in pages {
                page.close()
                view.stopLoading()
                view.configuration.userContentController.removeScriptMessageHandler(forName: "rainPasswords", contentWorld: BrowserScripts.passwordsWorld)
            }
        }
        func arrive(_ path: String, in view: WKWebView, line: UInt = #line) async throws {
            try await eventually({ !view.isLoading && view.url?.path == path }, line: line)
            try await eventuallyAsync({ (try? await view.evaluateJavaScript("document.readyState === 'complete'")) as? Bool == true }, line: line)
        }
        func open(_ server: PlaylistFixtureServer, _ path: String, in view: WKWebView) async throws {
            view.load(URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)\(path)"))))
            try await arrive(path, in: view)
        }
        func type(_ text: String, into view: WKWebView, keyCode: UInt16 = 0) async throws {
            let window = try XCTUnwrap(view.window)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
            for char in text {
                for kind: NSEvent.EventType in [.keyDown, .keyUp] {
                    window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: kind, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                        characters: String(char), charactersIgnoringModifiers: String(char), isARepeat: false, keyCode: keyCode)))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func click(_ id: String, in view: WKWebView) async throws {
            let window = try XCTUnwrap(view.window)
            let measured = try await view.evaluateJavaScript(
                "(r => [r.x + r.width / 2, r.y + r.height / 2])(document.getElementById('\(id)').getBoundingClientRect())")
            let center = try XCTUnwrap(measured as? [Double])
            let location = view.convert(NSPoint(x: center[0], y: view.isFlipped ? center[1] : view.bounds.height - center[1]), to: nil)
            // The pointer moves onto the control first, so a hover shade applies as it would.
            for kind: NSEvent.EventType in [.mouseMoved, .leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: kind == .mouseMoved ? 0 : 1, pressure: kind == .leftMouseDown ? 1 : 0))
                switch kind {
                case .mouseMoved: view.mouseMoved(with: event); try await Task.sleep(for: .milliseconds(100))
                case .leftMouseDown: view.mouseDown(with: event)
                default: view.mouseUp(with: event)
                }
            }
        }
        func enter(_ text: String, in field: String, of view: WKWebView) async throws {
            _ = try await view.evaluateJavaScript("document.getElementById('\(field)').focus()")
            try await type(text, into: view)
        }
        /// Nothing is offered to save, a moment after the page settled: longer than a submitted
        /// form's 2 s wait.
        func nothingOffered(_ page: PasswordPageController, _ what: String, after wait: Duration = .milliseconds(2500),
                            line: UInt = #line) async throws {
            try await Task.sleep(for: wait)
            XCTAssertNil(page.prompt, what, line: line)
            XCTAssertNil(page.candidate, what, line: line)
        }

        let (view, page) = make()
        func signIn(_ password: String, at path: String = "/password", in view: WKWebView) async throws {
            try await open(site, path, in: view)
            try await enter(password, in: "pw", of: view)
            try await click("next", in: view)
            try await arrive("/welcome", in: view)
        }
        // The address is sent on the email step, so every password below has a username.
        try await open(site, "/email", in: view)
        try await enter("step@example.com", in: "email", of: view)
        try await click("next", in: view)
        try await arrive("/password", in: view)
        try await enter("wrong-password", in: "pw", of: view)
        try await click("next", in: view)
        try await nothingOffered(page, "a wrong password stays on the page, marked invalid")
        try await open(site, "/password", in: view)
        try await enter("abandoned-password", in: "pw", of: view)
        try await click("other", in: view)
        try await arrive("/selection", in: view)
        try await nothingOffered(page, "Try another way isn't the step's Next")
        try await open(site, "/password", in: view)
        try await enter("quiet-wrong", in: "pw", of: view)
        try await click("next", in: view)
        try await eventuallyAsync { (try? await view.evaluateJavaScript("document.body.innerText.includes('Wrong password')")) as? Bool == true }
        try await click("help", in: view)
        try await arrive("/help", in: view)
        try await nothingOffered(page, "a link after the send: the sign-in didn't go on by itself")
        try await open(site, "/password", in: view)
        try await enter("page-sent-password", in: "pw", of: view)
        _ = try await view.evaluateJavaScript("document.getElementById('next').click()")
        try await arrive("/welcome", in: view)
        try await nothingOffered(page, "the page's own click isn't the person's")
        try await open(other, "/password", in: view)
        try await enter("other-site-password", in: "pw", of: view)
        try await click("next", in: view)
        try await arrive("/welcome", in: view)
        try await nothingOffered(page, "the address belongs to its own site")
        let (tab, tabPage) = make()
        try await signIn("another-tab-password", in: tab)
        try await nothingOffered(tabPage, "and to its own tab")

        // The sign-in goes through: the address from the email step, the password just typed.
        try await signIn("right-password", in: view)
        try await eventually { page.prompt != nil }
        let offer = try XCTUnwrap(page.prompt?.candidate.login)
        XCTAssertEqual([offer.username, offer.password, offer.origin.host, "\(offer.origin.port ?? 0)"],
                       ["step@example.com", "right-password", "127.0.0.1", "\(site.port)"])
        await page.savePrompt()
        let saved = try await store.allLogins().map(\.username)
        XCTAssertEqual(saved, ["step@example.com"])
        try await signIn("unlock-password", in: view)
        try await nothingOffered(page, "the address is used up: a later lone password isn't paired with it")

        // Saved, both steps offer it, and the same sign-in again offers nothing.
        try await open(site, "/email", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('email').focus()")
        try await eventually { page.focus?.step == "username" && page.suggestions.map(\.username) == ["step@example.com"] }
        try await type("step@example.com", into: view)
        try await click("next", in: view)
        try await arrive("/password", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('pw').focus()")
        try await eventually { page.focus?.step == "password" && page.suggestions.map(\.username) == ["step@example.com"] }
        try await type("right-password", into: view)
        try await click("next", in: view)
        try await arrive("/welcome", in: view)
        try await nothingOffered(page, "a login saved with the same password")

        // Both steps in one document, as a single-page sign-in: a new password is offered.
        try await open(site, "/email-inline", in: view)
        try await enter("step@example.com", in: "email", of: view)
        try await click("next", in: view)
        try await eventuallyAsync { (try? await view.evaluateJavaScript("!!document.getElementById('pw')")) as? Bool == true }
        try await enter("newer-password", in: "pw", of: view)
        try await click("next", in: view)
        try await arrive("/welcome", in: view)
        try await eventually { page.prompt?.candidate.login.password == "newer-password" }
        XCTAssertEqual(page.prompt?.candidate.login.username, "step@example.com")
        page.notNow()

        // Arriving from an account list: the page keeps the address in a username field. Enter
        // with a wrong password draws a new field; the old form path offered it on Enter. The
        // right one hides the field for the next step on the same page.
        try await open(site, "/password-kept", in: view)
        try await enter("spa-wrong", in: "pw", of: view)
        try await type("\r", into: view, keyCode: 36)
        // Past the 2 s a removed field waits, so a missed redraw would show.
        try await nothingOffered(page, "a field drawn again is a wrong password", after: .seconds(4))
        try await enter("spa-right", in: "pw", of: view)
        try await type("\r", into: view, keyCode: 36)
        try await eventually { page.prompt?.candidate.login.username == "kept@example.com" }
        XCTAssertEqual(page.prompt?.candidate.login.password, "spa-right")
        page.notNow()

        try await signIn("new-password-here", at: "/new-password", in: view)
        try await nothingOffered(page, "a new password isn't a sign-in")
        let (privateView, privatePage) = make(private: true)
        try await open(site, "/email", in: privateView)
        try await enter("private@example.com", in: "email", of: privateView)
        try await click("next", in: privateView)
        try await arrive("/password", in: privateView)
        try await enter("private-password", in: "pw", of: privateView)
        try await click("next", in: privateView)
        try await arrive("/welcome", in: privateView)
        try await nothingOffered(privatePage, "a private window")
        let all = try await store.allLogins()
        XCTAssertEqual(all.map(\.username), ["step@example.com"], "nothing else was saved")
        let password = try await store.password(for: try XCTUnwrap(all.first).id)
        XCTAssertEqual(password, "right-password")
    }

    func testSaveFillOriginAuthenticationPrivateAndGeneratedFlow() async throws {
        executionTimeAllowance = 120
        let oldStore = RainPasswords.store
        let oldNever = RainPasswords.neverSave
        let oldAuth = RainPasswords.authenticator
        defer { RainPasswords.useForTesting(store: oldStore, neverSave: oldNever, authenticator: oldAuth) }
        let store = InMemoryCredentialStore()
        let auth = StubLoginAuthenticator(result: true)
        RainPasswords.useForTesting(store: store, neverSave: PageNeverSaveList(), authenticator: auth)
        let server = try PlaylistFixtureServer()
        let child = try PlaylistFixtureServer()
        defer { server.stop(); child.stop() }
        let form = """
        <form onsubmit="event.preventDefault()"><input id="u" autocomplete="username"><input id="p" type="password"><button>Continue</button></form>
        """
        let controlled = """
        <script>const state = {};
        addEventListener('input', e => { state[e.target.id] = e.target.value;
          for (const i of document.querySelectorAll('input')) if (i.value !== (state[i.id] || '')) i.value = state[i.id] || ''; });</script>
        """
        server.setRoutes(["/away": "<p>Another document</p>", "/login": form, "/signup": """
        <form onsubmit="event.preventDefault()"><input id="u"><input id="p" type="password" autocomplete="new-password"><input id="confirm" type="password" autocomplete="new-password"><button>Continue</button></form>
        """, "/frame": """
        <script>addEventListener('message', e => { if(e.data === 'child-ready') document.body.dataset.childReady = 'yes'; if(e.data === 'child-empty') document.body.dataset.childEmpty = 'yes'; });</script>
        <iframe src='http://127.0.0.1:\(child.port)/child'></iframe>
        """, "/same": "<iframe style='width:750px;height:400px' src='/signup'></iframe>",
        "/identifier": """
        <input id="email" type="text" name="identifier" autocomplete="username webauthn">
        <input type="password" name="hiddenPassword" aria-hidden="true" tabindex="-1" style="position:absolute;width:0;height:0;border:0;padding:0">
        <iframe id="beside" src="/away" style="position:absolute;width:0;height:0;border:0"></iframe>
        <button>Next</button><input id="search" type="search">
        <form onsubmit="event.preventDefault()"><input id="name" type="text"><input id="news" type="email"><button>Subscribe</button></form>
        """, "/focused-email": """
        <section id="card" style="opacity:0"><form onsubmit="event.preventDefault()"><span style="display:inline-block;position:relative">
        <input id="email" type="email" name="email" autocomplete="email" style="width:240px">
        <button type="button" id="clear" style="position:absolute;right:2px;top:2px;width:14px;height:14px;padding:0">×</button></span>
        <button>Continue</button></form></section>
        <script>document.getElementById('email').focus(); setTimeout(() => { document.getElementById('card').style.opacity = '1'; }, 300)</script>
        """, "/password-step": """
        <form onsubmit="event.preventDefault()"><input id="hidden-email" type="email" name="identifier" value="kept@example.com" hidden>
        <input id="pw" type="password" name="Passwd" autocomplete="current-password"><button>Next</button></form>
        """, "/lone-password": """
        <form onsubmit="event.preventDefault()"><input id="pw" type="password" autocomplete="current-password"><button>Sign in</button></form>
        <form onsubmit="event.preventDefault()"><input id="cvc" type="password" autocomplete="cc-csc"></form>
        <form onsubmit="event.preventDefault()"><input id="pin" type="password" inputmode="numeric" maxlength="6"></form>
        """,
        // Draws every field from its own state on each input event, as a React form does.
        "/controlled": """
        <form onsubmit="event.preventDefault()"><input id="u" type="email" autocomplete="username"><input id="p" type="password"><button>Continue</button></form>
        \(controlled)
        """, "/controlled-signup": """
        <form onsubmit="event.preventDefault()"><input id="u" type="email"><input id="p" type="password" autocomplete="new-password"><input id="confirm" type="password" autocomplete="new-password"><button>Continue</button></form>
        \(controlled)
        """,
        // A web host's checkout: the hidden sign-in for existing customers, the address, the new
        // password and a security question all sit in one form.
        "/checkout": """
        <form onsubmit="event.preventDefault()"><div style="display:none"><input type="text" name="loginemail"><input id="signin" type="password" name="loginpassword"></div>
        <input id="mail" type="email" name="email"><input id="zip" type="text" name="postcode"><br>
        <input id="p" type="password" name="password"><div id="gap"></div><input id="confirm" type="password" name="password2"><br>
        <select name="securityqid"><option>Please choose a security question</option></select>
        <input id="answer" type="password" name="securityqans"><div style="height:1500px"></div><button id="order">Order</button></form>
        """,
        "/change": """
        <form onsubmit="event.preventDefault()"><input id="old" type="password" name="old_password"><input id="p" type="password" name="password"><input id="confirm" type="password" name="password2"><button>Change</button></form>
        """,
        "/shadow": "<div id='host'></div><script>document.getElementById('host').attachShadow({mode:'open'}).innerHTML = `\(form)`;</script>"])

        child.setRoutes(["/child": form + """
        <script>setTimeout(()=>{document.getElementById('u').focus(); parent.postMessage('child-ready','*');},300);
        addEventListener('message', () => { if(document.getElementById('p').value === '') parent.postMessage('child-empty','*'); });</script>
        """])

        var navigationObservers: [PasswordFlowNavigationObserver] = []
        func make(_ privateMode: Bool = false) -> (WKWebView, PasswordPageController) {
            let configuration = BrowserRuntime.makeWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            let controller = PasswordPageController(webView: view, isPrivate: privateMode)
            let observer = PasswordFlowNavigationObserver(controller)
            navigationObservers.append(observer)
            view.navigationDelegate = observer
            BrowserScripts.installPasswords(on: configuration.userContentController, handler: controller)
            return (view, controller)
        }
        var windows: [NSWindow] = []
        func host(_ view: WKWebView) {
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            windows.append(window)
        }
        let (view, page) = make()
        let (privateView, privatePage) = make(true)
        host(view); host(privateView)
        defer {
            withExtendedLifetime(navigationObservers) {}
            for window in windows { window.orderOut(nil); window.close() }
            for (webView, controller) in [(view, page), (privateView, privatePage)] {
                controller.close()
                webView.stopLoading()
                webView.configuration.userContentController.removeScriptMessageHandler(forName: "rainPasswords", contentWorld: BrowserScripts.passwordsWorld)
            }
        }
        func load(_ path: String, in webView: WKWebView) async throws {
            webView.load(URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)\(path)")!))
            try await eventually { !webView.isLoading && webView.url?.path == path }
            // Ensure the at-document-end script is installed, without invoking its bridge from the page world.
            try await eventuallyAsync {
                (try? await webView.evaluateJavaScript("document.readyState === 'complete'")) as? Bool == true
            }
        }
        func type(_ text: String, into webView: WKWebView, keyCode: UInt16 = 0) async throws {
            let window = try XCTUnwrap(webView.window)
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(webView)
            for char in text {
                let value = String(char)
                for kind: NSEvent.EventType in [.keyDown, .keyUp] {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: kind, location: .zero,
                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: keyCode))
                    window.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        /// A left click in the middle of the field. It goes to the web view itself: `sendEvent`
        /// never reaches the web process unless the app is key (`LinkPreviewTests`), and this
        /// still reaches the page as a trusted event.
        func click(_ id: String, in webView: WKWebView) async throws {
            let window = try XCTUnwrap(webView.window)
            let center = try await webView.evaluateJavaScript(
                "(r => [r.x + r.width / 2, r.y + r.height / 2])(document.getElementById('\(id)').getBoundingClientRect())")
            let css = try XCTUnwrap(center as? [Double])
            let viewPoint = NSPoint(x: css[0], y: webView.isFlipped ? css[1] : webView.bounds.height - css[1])
            let location = webView.convert(viewPoint, to: nil)
            func mouse(_ kind: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0))
            }
            webView.mouseDown(with: try mouse(.leftMouseDown))
            webView.mouseUp(with: try mouse(.leftMouseUp))
        }
        func submit(_ webView: WKWebView) async throws {
            _ = try await webView.evaluateJavaScript("document.getElementById('u').focus()")
            try await type("fixture-user", into: webView)
            _ = try await webView.evaluateJavaScript("document.getElementById('p').focus()")
            try await type("fixture-password", into: webView)
            try await type("\r", into: webView, keyCode: 36)
        }
        try await load("/login", in: view)
        let bridgeAbsent = try await view.evaluateJavaScript("typeof window.webkit?.messageHandlers?.rainPasswords === 'undefined'")
        XCTAssertTrue(bridgeAbsent as? Bool == true)
        _ = try await view.evaluateJavaScript("document.getElementById('p').value='forged'; document.querySelector('form').dispatchEvent(new Event('submit', {bubbles:true}));")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(page.candidate)
        _ = try await view.evaluateJavaScript("document.getElementById('p').value=''")
        try await submit(view)
        try await eventually { page.candidate != nil }
        let origin = try XCTUnwrap(LoginOrigin(scheme: "http", host: "127.0.0.1", port: Int(server.port)))
        XCTAssertEqual(page.candidate?.login.origin, origin)
        try await eventually { page.prompt != nil }
        await page.savePrompt()
        let rows = try await store.logins(for: origin)
        XCTAssertEqual(rows.count, 1)
        let login = try XCTUnwrap(rows.first)
        try await load("/login", in: view)
        let emptyOnLoad = try await view.evaluateJavaScript("document.getElementById('u').value === '' && document.getElementById('p').value === ''")
        XCTAssertTrue(emptyOnLoad as? Bool == true)
        _ = try await view.evaluateJavaScript("document.getElementById('u').focus()")
        try await eventually { page.suggestions.count == 1 }
        await page.choose(login)
        XCTAssertEqual(auth.reasons.count, 1)
        let filled = try await view.evaluateJavaScript("document.getElementById('u').value === 'fixture-user' && document.getElementById('p').value === 'fixture-password'")
        XCTAssertTrue(filled as? Bool == true)
        try await eventually { page.isPasswordSensitive }
        // The field is focused and edited by Rain's real fill. Synthetic Enter
        // must fail its own trust guard, independently of the submit-intent gate.
        _ = try await view.evaluateJavaScript("document.getElementById('p').focus(); document.getElementById('p').dispatchEvent(new KeyboardEvent('keydown', {key:'Enter', bubbles:true, composed:true}));")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(page.candidate)
        // A script-triggered requestSubmit must also fail after Rain filled the form.
        _ = try await view.evaluateJavaScript("document.querySelector('form').requestSubmit()")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(page.candidate)
        try await load("/away", in: view)
        XCTAssertFalse(page.isPasswordSensitive)
        view.goBack()
        try await eventually { !view.isLoading && view.url?.path == "/login" && page.isPasswordSensitive }
        try await load("/login", in: view)
        XCTAssertFalse(page.isPasswordSensitive)

        // A visible username must never send a password to an offscreen trap.
        try await load("/login", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('u').focus()")
        try await eventually { page.focus != nil }
        _ = try await view.evaluateJavaScript("document.getElementById('p').style.cssText='position:absolute;left:-10000px'")
        await page.choose(login)
        let trapEmpty = try await view.evaluateJavaScript("document.getElementById('p').value === ''")
        XCTAssertTrue(trapEmpty as? Bool == true)

        // One choice fills both fields of a page that redraws them from its own state on every
        // input event, from either field.
        for field in ["u", "p"] {
            try await load("/controlled", in: view)
            _ = try await view.evaluateJavaScript("document.getElementById('\(field)').focus()")
            try await eventually { page.focus != nil }
            await page.choose(login)
            let both = try await view.evaluateJavaScript("[state.u, state.p, document.getElementById('u').value, document.getElementById('p').value].join()") as? String
            XCTAssertEqual(both, "fixture-user,fixture-password,fixture-user,fixture-password", "chosen on \(field)")
        }
        // The page's own code runs between the two: a password field it hides, turns into text
        // or moves out of the form once the username arrives gets nothing.
        for trap in ["p.style.cssText = 'position:absolute;left:-10000px'", "p.type = 'text'", "document.body.append(p)"] {
            try await load("/login", in: view)
            _ = try await view.evaluateJavaScript("(() => { const u = document.getElementById('u'), p = document.getElementById('p'); u.addEventListener('input', () => { \(trap) }); u.focus(); return true; })()")
            try await eventually { page.focus != nil }
            await page.choose(login)
            let trapped = try await view.evaluateJavaScript("document.getElementById('u').value + '|' + document.getElementById('p').value") as? String
            XCTAssertEqual(trapped, "fixture-user|", trap)
        }

        // Suspend authentication, then move focus before releasing it.
        try await load("/login", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('u').focus()")
        try await eventually { page.focus != nil }
        let suspendedAuth = SuspendedPageAuthenticator()
        RainPasswords.useForTesting(store: RainPasswords.store, neverSave: RainPasswords.neverSave, authenticator: suspendedAuth)
        let choosing = Task { await page.choose(login) }
        try await eventually { suspendedAuth.continuation != nil }
        _ = try await view.evaluateJavaScript("const other=document.createElement('input'); document.body.append(other); other.focus()")
        suspendedAuth.resolve()
        await choosing.value
        let movedEmpty = try await view.evaluateJavaScript("document.getElementById('p').value === ''")
        XCTAssertTrue(movedEmpty as? Bool == true)
        RainPasswords.useForTesting(store: RainPasswords.store, neverSave: RainPasswords.neverSave, authenticator: auth)
        let authenticationCount = auth.reasons.count

        // Even a matching child-origin credential gets no suggestion or fill.
        let childOrigin = try XCTUnwrap(LoginOrigin(scheme: "http", host: "127.0.0.1", port: Int(child.port)))
        let childStore = InMemoryCredentialStore()
        _ = try await childStore.save(NewLogin(origin: childOrigin, username: "child", password: "child-fixture"))
        let childRows = try await childStore.logins(for: childOrigin)
        let childLogin = try XCTUnwrap(childRows.first)
        RainPasswords.useForTesting(store: childStore, neverSave: RainPasswords.neverSave, authenticator: RainPasswords.authenticator)
        try await load("/frame", in: view)
        try await eventuallyAsync { (try? await view.evaluateJavaScript("document.body.dataset.childReady === 'yes'")) as? Bool == true }
        XCTAssertNil(page.focus)
        XCTAssertTrue(page.suggestions.isEmpty)
        await page.choose(childLogin)
        _ = try await view.evaluateJavaScript("document.querySelector('iframe').contentWindow.postMessage('check','*')")
        try await eventuallyAsync { (try? await view.evaluateJavaScript("document.body.dataset.childEmpty === 'yes'")) as? Bool == true }
        XCTAssertEqual(auth.reasons.count, authenticationCount)
        RainPasswords.useForTesting(store: store, neverSave: RainPasswords.neverSave, authenticator: RainPasswords.authenticator)

        // Hide a same-origin embedding after suggestions, then revalidate fill.
        try await load("/same", in: view)
        try await eventuallyAsync { (try? await view.evaluateJavaScript("document.querySelector('iframe').contentDocument?.getElementById('u') != null")) as? Bool == true }
        _ = try await view.evaluateJavaScript("document.querySelector('iframe').contentDocument.getElementById('u').focus()")
        try await eventually { page.focus != nil }
        // The page's own scroll moves the frame's fields, and so does the frame's: each still
        // closes their suggestions.
        for scroller in ["window", "document.querySelector('iframe').contentWindow"] {
            _ = try await view.evaluateJavaScript("\(scroller).dispatchEvent(new Event('scroll')); true")
            try await eventually { page.focus == nil }
            _ = try await view.evaluateJavaScript("(f => { f.blur(); f.focus(); return true; })(document.querySelector('iframe').contentDocument.getElementById('u'))")
            try await eventually { page.focus != nil }
        }
        _ = try await view.evaluateJavaScript("document.querySelector('iframe').style.opacity = '0.01'")
        await page.choose(login)
        let invisibleEmpty = try await view.evaluateJavaScript("document.querySelector('iframe').contentDocument.getElementById('p').value === ''")
        XCTAssertTrue(invisibleEmpty as? Bool == true)
        page.hideSuggestions()
        _ = try await view.evaluateJavaScript("document.querySelector('iframe').contentDocument.getElementById('confirm').focus()")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(page.focus)

        // Input is retargeted to the host at document listeners.
        try await load("/shadow", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('host').shadowRoot.getElementById('p').focus()")
        try await type("shadow-fixture", into: view)
        _ = try await view.evaluateJavaScript("document.getElementById('host').shadowRoot.getElementById('p').type = 'text'")
        try await eventually { page.isPasswordSensitive }

        try await load("/login", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('u').focus()")
        try await eventually { page.focus?.origin == origin }
        let secure = try XCTUnwrap(LoginOrigin(scheme: "https", host: "127.0.0.1", port: Int(server.port)))
        _ = try await store.save(NewLogin(origin: secure, username: "secure", password: "secure-fixture"))
        let secureRows = try await store.logins(for: secure)
        await page.choose(try XCTUnwrap(secureRows.first))
        XCTAssertEqual(auth.reasons.count, authenticationCount)
        auth.result = false
        await page.choose(login)
        let refused = try await view.evaluateJavaScript("document.getElementById('u').value === '' && document.getElementById('p').value === ''")
        XCTAssertTrue(refused as? Bool == true)
        XCTAssertEqual(auth.reasons.count, authenticationCount + 1)

        try await load("/login", in: privateView)
        try await submit(privateView)
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertNil(privatePage.candidate)
        XCTAssertNil(privatePage.prompt)
        let afterPrivate = try await store.allLogins()
        XCTAssertEqual(afterPrivate.count, 2)

        auth.result = true
        try await load("/signup", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('confirm').focus()")
        try await eventually { page.generatedPreview != nil }
        let generated = try XCTUnwrap(page.generatedPreview)
        XCTAssertTrue(generated.count == 20 && generated.split(separator: "-").allSatisfy { $0.count == 6 })
        await page.useStrongPassword()
        let generatedFields = try await view.evaluateJavaScript("document.getElementById('p').value.length === 20 && document.getElementById('p').value === document.getElementById('confirm').value")
        XCTAssertTrue(generatedFields as? Bool == true)
        _ = try await view.evaluateJavaScript("document.getElementById('u').focus()")
        try await type("generated-user", into: view)
        _ = try await view.evaluateJavaScript("document.getElementById('p').focus()")
        try await type("\r", into: view, keyCode: 36)
        try await eventuallyAsync { (try? await store.logins(for: origin).count) == 2 }
        XCTAssertNil(page.prompt)
        let generatedRows = try await store.logins(for: origin)
        let generatedLogin = try XCTUnwrap(generatedRows.first { $0.username == "generated-user" })
        // Even the test reads the secret only after authenticating.
        let authenticated = await auth.authenticate(reason: "verify fixture")
        XCTAssertTrue(authenticated)
        let stored = try await store.password(for: generatedLogin.id)
        XCTAssertTrue(stored == generated)

        // A strong password reaches both fields of a page that redraws them, too.
        try await load("/controlled-signup", in: privateView)
        _ = try await privateView.evaluateJavaScript("document.getElementById('p').focus()")
        try await eventually { privatePage.generatedPreview != nil }
        let redrawn = try XCTUnwrap(privatePage.generatedPreview)
        await privatePage.useStrongPassword()
        let confirmed = try await privateView.evaluateJavaScript("[document.getElementById('p').value, document.getElementById('confirm').value]") as? [String]
        XCTAssertEqual(confirmed, [redrawn, redrawn])

        // A checkout's strong password goes to the new password and its confirmation only, from
        // either one, also when the confirmation is below the fold. The hidden sign-in password
        // used to stop it, and the security answer would have got it too.
        let values = "['signin','p','confirm','answer'].map(id => document.getElementById(id).value)"
        for (field, setup) in [("confirm", ""), ("p", ""), ("p", "document.getElementById('gap').style.height = '900px';"),
                               ("p", "document.getElementById('answer').name = 'x7';")] {
            try await load("/checkout", in: privateView)
            _ = try await privateView.evaluateJavaScript("\(setup) document.getElementById('\(field)').focus()")
            try await eventually { privatePage.generatedPreview != nil }
            let offered = try XCTUnwrap(privatePage.generatedPreview)
            await privatePage.useStrongPassword()
            let filled = try await privateView.evaluateJavaScript(values) as? [String]
            XCTAssertEqual(filled, ["", offered, offered, ""], "\(field) \(setup)")
            XCTAssertTrue(privatePage.hasGeneratedPassword)
        }
        // The password in use is left alone when it's changed.
        try await load("/change", in: privateView)
        _ = try await privateView.evaluateJavaScript("document.getElementById('p').focus()")
        try await eventually { privatePage.generatedPreview != nil }
        let changed = try XCTUnwrap(privatePage.generatedPreview)
        await privatePage.useStrongPassword()
        let changedFields = try await privateView.evaluateJavaScript("['old','p','confirm'].map(id => document.getElementById(id).value)") as? [String]
        XCTAssertEqual(changedFields, ["", changed, changed])

        // Sent after the answer is typed, with the password scrolled away: Rain keeps the strong
        // password, not the answer, and with the email, not the postcode.
        try await load("/checkout", in: view)
        for (field, text) in [("mail", "checkout@example.com"), ("zip", "12345")] {
            _ = try await view.evaluateJavaScript("document.getElementById('\(field)').focus()")
            try await type(text, into: view)
        }
        _ = try await view.evaluateJavaScript("document.getElementById('p').focus()")
        try await eventually { page.generatedPreview != nil }
        let ordered = try XCTUnwrap(page.generatedPreview)
        await page.useStrongPassword()
        _ = try await view.evaluateJavaScript("document.getElementById('answer').focus()")
        try await type("fixture-answer", into: view)
        _ = try await view.evaluateJavaScript("document.getElementById('order').scrollIntoView()")
        try await type("\r", into: view, keyCode: 36)
        try await eventuallyAsync { (try? await store.logins(for: origin).contains { $0.username == "checkout@example.com" }) == true }
        let orderedRows = try await store.logins(for: origin)
        let orderedLogin = try XCTUnwrap(orderedRows.first { $0.username == "checkout@example.com" })
        let kept = try await store.password(for: orderedLogin.id)
        XCTAssertTrue(kept == ordered)

        // Generated plaintext belongs to this private iframe document only.
        try await load("/same", in: privateView)
        try await eventuallyAsync { (try? await privateView.evaluateJavaScript("document.querySelector('iframe').contentDocument?.getElementById('confirm') != null")) as? Bool == true }
        _ = try await privateView.evaluateJavaScript("document.querySelector('iframe').contentDocument.getElementById('confirm').focus()")
        try await eventually { privatePage.generatedPreview != nil }
        await privatePage.useStrongPassword()
        XCTAssertTrue(privatePage.hasGeneratedPassword)
        _ = try await privateView.evaluateJavaScript("document.querySelector('iframe').src = '/login'")
        try await eventually { !privatePage.hasGeneratedPassword }
        XCTAssertNil(privatePage.candidate)

        // Sign-ins that ask for the email first: the email
        // step has no password field (a large site's has no form, and a hidden zero-size
        // password field beside it), and the password step hides the email or has none.
        // Rain offers the site's logins on each step and fills only that step's field, after
        // Touch ID, and the email step never reads the password.
        let counting = ReadCountingPageStore(base: store)
        RainPasswords.useForTesting(store: counting, neverSave: RainPasswords.neverSave, authenticator: RainPasswords.authenticator)
        try await load("/identifier", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('email').focus()")
        try await eventually { page.focus != nil && page.suggestions.contains { $0.username == "fixture-user" } }
        // Google's sign-in loads hidden frames beside the email step that resize and leave. A
        // frame that doesn't hold the offer neither moves it nor ends it.
        _ = try await view.evaluateJavaScript("""
        (() => { const f = document.getElementById('beside'); f.onload = () => { document.body.dataset.beside = 'left'; };
          f.style.width = '1px'; f.src = '/away?again'; return true; })()
        """)
        try await eventuallyAsync { (try? await view.evaluateJavaScript("document.body.dataset.beside")) as? String == "left" }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(page.focus, "A hidden frame beside the email step closed its suggestions")
        XCTAssertTrue(page.suggestions.contains { $0.username == "fixture-user" })
        let stepLogin = try XCTUnwrap(page.suggestions.first { $0.username == "fixture-user" })
        let beforeSteps = auth.reasons.count
        await page.choose(stepLogin)
        let emailStep = try await view.evaluateJavaScript("document.getElementById('email').value") as? String
        XCTAssertEqual(emailStep, "fixture-user")
        XCTAssertEqual(auth.reasons.count, beforeSteps + 1, "The email step filled without Touch ID")
        XCTAssertEqual(counting.passwordReads, 0, "The email step read the password")
        // A search field, and an email box among other fields (a newsletter), are no sign-in.
        for other in ["search", "news"] {
            _ = try await view.evaluateJavaScript("document.getElementById('email').blur(); document.getElementById('email').focus()")
            try await eventually { page.focus != nil }
            _ = try await view.evaluateJavaScript("document.getElementById('\(other)').focus()")
            try await eventually { page.focus == nil }
        }
        // While Touch ID is up, the page turns the email field into a password field: the
        // step no longer matches, nothing is written and no secret is read.
        _ = try await view.evaluateJavaScript("const e = document.getElementById('email'); e.value = ''; e.blur(); e.focus()")
        try await eventually { page.focus != nil }
        let swapAuth = SuspendedPageAuthenticator()
        RainPasswords.useForTesting(store: counting, neverSave: RainPasswords.neverSave, authenticator: swapAuth)
        let swapping = Task { await page.choose(stepLogin) }
        try await eventually { swapAuth.continuation != nil }
        _ = try await view.evaluateJavaScript("document.getElementById('email').type = 'password'")
        swapAuth.resolve()
        await swapping.value
        let swapped = try await view.evaluateJavaScript("document.getElementById('email').value") as? String
        XCTAssertEqual(swapped, "")
        XCTAssertEqual(counting.passwordReads, 0, "A swapped email step read the password")
        RainPasswords.useForTesting(store: counting, neverSave: RainPasswords.neverSave, authenticator: auth)
        // The page focuses its email step itself while it loads and while its card is still
        // transparent, before Rain's script is added at document end: no focusin reaches the
        // script, and none comes once the card shows or when the person clicks the field (the
        // reported bug: the caret was in the email field and nothing was offered).
        // Rain offers once the field shows, and again on a click.
        let earlierDocument = page.focus?.documentID
        try await load("/focused-email", in: view)
        let focusedEmail = { page.focus?.step == "username" && page.focus?.documentID != earlierDocument
            && page.suggestions.contains { $0.username == "fixture-user" } }
        try await eventually { focusedEmail() }
        page.hideSuggestions()
        XCTAssertNil(page.focus)
        try await click("email", in: view)
        try await eventually { focusedEmail() }
        // A click on a button laid over the field closes them.
        try await click("clear", in: view)
        try await eventually { page.focus == nil }
        try await load("/password-step", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('pw').focus()")
        try await eventually { page.focus != nil && !page.suggestions.isEmpty }
        await page.choose(stepLogin)
        let passwordStep = try await view.evaluateJavaScript("[document.getElementById('pw').value, document.getElementById('hidden-email').value]") as? [String]
        XCTAssertEqual(passwordStep, ["fixture-password", "kept@example.com"], "The password step must fill the password only")
        XCTAssertEqual(auth.reasons.count, beforeSteps + 2)
        XCTAssertEqual(counting.passwordReads, 1)
        // Moved offscreen while Touch ID is up, the password field gets nothing.
        _ = try await view.evaluateJavaScript("const p = document.getElementById('pw'); p.value = ''; p.blur(); p.focus()")
        try await eventually { page.focus != nil }
        let moveAuth = SuspendedPageAuthenticator()
        RainPasswords.useForTesting(store: counting, neverSave: RainPasswords.neverSave, authenticator: moveAuth)
        let moving = Task { await page.choose(stepLogin) }
        try await eventually { moveAuth.continuation != nil }
        _ = try await view.evaluateJavaScript("document.getElementById('pw').style.cssText = 'position:absolute;left:-10000px'")
        moveAuth.resolve()
        await moving.value
        let offscreen = try await view.evaluateJavaScript("document.getElementById('pw').value") as? String
        XCTAssertEqual(offscreen, "")
        RainPasswords.useForTesting(store: counting, neverSave: RainPasswords.neverSave, authenticator: auth)
        // A lone password field is never offered to save (no username to save it under),
        // and a card's security code is no sign-in field.
        try await load("/lone-password", in: view)
        _ = try await view.evaluateJavaScript("document.getElementById('pw').focus()")
        try await eventually { page.focus != nil }
        try await type("lone-fixture", into: view)
        try await type("\r", into: view, keyCode: 36)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(page.candidate)
        for code in ["cvc", "pin"] {
            _ = try await view.evaluateJavaScript("document.getElementById('pw').blur(); document.getElementById('pw').focus()")
            try await eventually { page.focus != nil }
            _ = try await view.evaluateJavaScript("document.getElementById('\(code)').focus()")
            try await eventually { page.focus == nil }
        }
        RainPasswords.useForTesting(store: store, neverSave: RainPasswords.neverSave, authenticator: RainPasswords.authenticator)

        // A failed store write retains recovery through the actual toolbar button.
        RainPasswords.useForTesting(store: FailingPageStore(base: store), neverSave: RainPasswords.neverSave, authenticator: RainPasswords.authenticator)
        try await load("/login", in: view)
        try await submit(view)
        _ = try await view.evaluateJavaScript("document.getElementById('p').focus()")
        try await type("-changed", into: view)
        try await type("\r", into: view, keyCode: 36)
        try await eventually { page.candidate != nil }
        await page.offerSave()
        await page.savePrompt()
        XCTAssertNotNil(page.prompt?.errorMessage)
        let address = ToolbarAddressView(frame: CGRect(x: 0, y: 0, width: 400, height: 30))
        address.bindPasswordPrompt(page)
        XCTAssertFalse(address.passwordButton.isHidden)
        // Simulate switching away, dismissing the transient presentation, and back.
        let presentation = PasswordPagePresentation()
        presentation.showPrompt(page.prompt, controller: page, anchor: view)
        presentation.dismiss()
        address.bindPasswordPrompt(nil)
        var presentations = 0
        page.onPrompt = { model in if model != nil { presentations += 1 } }
        address.bindPasswordPrompt(page)
        XCTAssertEqual(presentations, 0)
        address.passwordButton.performClick(nil)
        try await eventually { presentations == 1 }
        XCTAssertNotNil(page.prompt?.errorMessage)
        page.notNow()
        address.bindPasswordPrompt(page)
        XCTAssertTrue(address.passwordButton.isHidden)
    }
}

@MainActor
private final class PasswordFlowNavigationObserver: NSObject, WKNavigationDelegate {
    weak var controller: PasswordPageController?
    init(_ controller: PasswordPageController) { self.controller = controller }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.navigationType == .backForward, navigationAction.targetFrame?.isMainFrame == true {
            controller?.preparingForHistoryNavigation()
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        controller?.committed()
    }
}

@MainActor
private func eventually(_ condition: () -> Bool, line: UInt = #line) async throws {
    for _ in 0..<300 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(30))
    }
    throw PasswordFlowTimeout.expired(line: line)
}
@MainActor
private func eventuallyAsync(_ condition: () async throws -> Bool, line: UInt = #line) async throws {
    for _ in 0..<300 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(30))
    }
    throw PasswordFlowTimeout.expired(line: line)
}
private enum PasswordFlowTimeout: Error { case expired(line: UInt) }

@MainActor
private final class SuspendedPageAuthenticator: LoginAuthenticator {
    var continuation: CheckedContinuation<Bool, Never>?
    func authenticate(reason: String) async -> Bool {
        await withCheckedContinuation { continuation = $0 }
    }
    func resolve() { continuation?.resume(returning: true); continuation = nil }
}

@MainActor
/// Counts secret reads, so a username-only fill can prove it never read the password.
private final class ReadCountingPageStore: CredentialStore {
    let base: InMemoryCredentialStore
    private(set) var passwordReads = 0
    init(base: InMemoryCredentialStore) { self.base = base }
    var synchronization: CredentialSynchronization { base.synchronization }
    func logins(for origin: LoginOrigin) async throws -> [LoginSummary] { try await base.logins(for: origin) }
    func allLogins() async throws -> [LoginSummary] { try await base.allLogins() }
    func password(for id: LoginID) async throws -> String { passwordReads += 1; return try await base.password(for: id) }
    func containsIdentical(_ login: NewLogin) async throws -> Bool { try await base.containsIdentical(login) }
    func save(_ login: NewLogin) async throws -> LoginSaveResult { try await base.save(login) }
    func update(_ id: LoginID, username: String?, password: String?) async throws { try await base.update(id, username: username, password: password) }
    func delete(_ id: LoginID) async throws { try await base.delete(id) }
}

private final class FailingPageStore: CredentialStore {
    let base: InMemoryCredentialStore
    init(base: InMemoryCredentialStore) { self.base = base }
    var synchronization: CredentialSynchronization { base.synchronization }
    func logins(for origin: LoginOrigin) async throws -> [LoginSummary] { try await base.logins(for: origin) }
    func allLogins() async throws -> [LoginSummary] { try await base.allLogins() }
    func password(for id: LoginID) async throws -> String { try await base.password(for: id) }
    func containsIdentical(_ login: NewLogin) async throws -> Bool { try await base.containsIdentical(login) }
    func save(_ login: NewLogin) async throws -> LoginSaveResult { throw CredentialStoreError.keychain(-50) }
    func update(_ id: LoginID, username: String?, password: String?) async throws { throw CredentialStoreError.keychain(-50) }
    func delete(_ id: LoginID) async throws { throw CredentialStoreError.keychain(-50) }
}

@MainActor
private final class PageNeverSaveList: NeverSaveList {
    private var entries: Set<LoginOrigin> = []
    func contains(_ origin: LoginOrigin) -> Bool { entries.contains(origin) }
    func add(_ origin: LoginOrigin) { entries.insert(origin) }
    func remove(_ origin: LoginOrigin) { entries.remove(origin) }
    var origins: [LoginOrigin] { entries.sorted() }
}
