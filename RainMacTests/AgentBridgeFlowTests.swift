// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import WebKit
import XCTest
@testable import RainMac

/// mac-agent-bridge slice 1, driven the way Claude Code drives it: Apple's `nc` relaying MCP
/// lines to the agent socket in the test host's container.
@MainActor
final class AgentBridgeFlowTests: XCTestCase {
    private final class Presenter: AgentConsentPresenting, AgentHandOverPresenting {
        var asked: [AgentConsentRequest] = []
        var answers: [String: AgentConsentAnswer?] = [:]
        var offers: [AgentHandOver] = []
        var offerAnswers: [@MainActor (Bool) -> Void] = []
        func ask(_ request: AgentConsentRequest, answer: @escaping @MainActor (AgentConsentAnswer?) -> Void) -> () -> Void {
            asked.append(request)
            let reply = answers[request.registration.label] ?? nil
            DispatchQueue.main.async { answer(reply) }
            return {}
        }
        func offer(_ handOver: AgentHandOver, profileName: String?, answer: @escaping @MainActor (Bool) -> Void) -> () -> Void {
            offers.append(handOver)
            offerAnswers.append(answer)
            return {}
        }
    }

    /// `/usr/bin/nc -U <socket>`, as the owner registers it with an agent.
    private final class Client {
        let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private let lock = NSLock()
        private var buffer = Data()
        private var lines: [[String: Any]] = []
        private var nextID = 1

        init(socket: String) throws {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            process.arguments = ["-U", socket]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            output.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard let self else { return }
                self.lock.lock(); defer { self.lock.unlock() }
                if data.isEmpty { handle.readabilityHandler = nil; return }
                self.buffer.append(data)
                while let newline = self.buffer.firstIndex(of: 0x0A) {
                    let line = self.buffer[self.buffer.startIndex..<newline]
                    self.buffer.removeSubrange(self.buffer.startIndex...newline)
                    if let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] { self.lines.append(object) }
                }
            }
            try process.run()
        }

        @discardableResult
        func send(_ method: String, _ params: [String: Any]? = nil) throws -> Int {
            let id = nextID
            nextID += 1
            var message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
            if let params { message["params"] = params }
            var data = try JSONSerialization.data(withJSONObject: message)
            data.append(0x0A)
            input.fileHandleForWriting.write(data)
            return id
        }

        func reply(_ id: Int, timeout: TimeInterval = 30) async throws -> [String: Any] {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                lock.lock()
                let found = lines.first { ($0["id"] as? Int) == id }
                lock.unlock()
                if let found { return found }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTFail("no reply to request \(id) within \(timeout) s")
            throw CancellationError()
        }

        func call(_ tool: String, _ arguments: [String: Any] = [:], timeout: TimeInterval = 60) async throws -> (body: [String: Any], isError: Bool, image: Data?) {
            try await result(of: try send("tools/call", ["name": tool, "arguments": arguments]), tool, timeout: timeout)
        }

        /// The answer to a `tools/call` already sent, so a test can have several in flight.
        func result(of id: Int, _ tool: String, timeout: TimeInterval = 60) async throws -> (body: [String: Any], isError: Bool, image: Data?) {
            let reply = try await reply(id, timeout: timeout)
            let result = try XCTUnwrap(reply["result"] as? [String: Any], "\(tool): \(reply)")
            let content = result["content"] as? [[String: Any]] ?? []
            let text = content.first { $0["type"] as? String == "text" }?["text"] as? String ?? "{}"
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            let image = (content.first { $0["type"] as? String == "image" }?["data"] as? String).flatMap { Data(base64Encoded: $0) }
            return (body, result["isError"] as? Bool ?? false, image)
        }

        func close() {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }
    }

    private var workspaces: [BrowserWorkspace] = []
    private var clients: [Client] = []
    private var bridges: [AgentBridge] = []
    private var servers: [PlaylistFixtureServer] = []
    private var roots: [URL] = []
    private var savedSuppress = false

    override func setUp() {
        executionTimeAllowance = 240
        savedSuppress = EngineStore.shared.suppressEnginesForTesting
        EngineStore.shared.suppressEnginesForTesting = true
    }

    override func tearDown() async throws {
        for client in clients { client.close() }
        clients = []
        for bridge in bridges { await bridge.setEnabled(false) }
        bridges = []
        var closing = workspaces
        workspaces = []
        await UIReviewSnapshots.release(&closing, removing: [])
        for server in servers { server.stop() }
        servers = []
        for root in roots { try? FileManager.default.removeItem(at: root) }
        EngineStore.shared.suppressEnginesForTesting = savedSuppress
        try await super.tearDown()
    }

    func testAgentOpensReadsAndPhotographsPagesInItsOwnSessionWithoutTakingFocusAndStops() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/form": """
            <!doctype html><html><head><title>Agent fixture</title></head><body>
            <h1>Agent fixture</h1>
            <label for=name>Name</label><input id=name value="Ada">
            <label for=pw>Password</label><input id=pw type=password>
            <a href="/later">Later page</a>
            <iframe src="/file" style="width:40px;height:40px"></iframe>
            <script>
            document.getElementById('pw').value = 'hunter2-secret';
            alert('hello from the page');
            setTimeout(function () { location.href = 'mailto:someone@example.test'; }, 20);
            </script></body></html>
            """,
            "/later": """
            <!doctype html><title>Later</title><p id=s>Waiting</p>
            <script>setTimeout(function () { document.getElementById('s').textContent = 'Ready now'; }, 1200);</script>
            """,
        ])
        server.serveRoute(path: "/file", body: "binary", contentType: "application/octet-stream",
                          headers: ["Content-Disposition": "attachment; filename=\"x.bin\""])
        let base = "http://127.0.0.1:\(server.port)"

        // The owner's own window, which must not move while the agent works.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-flow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] }) }
        )
        workspaces.append(workspace)
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        let shown = try XCTUnwrap(window.spaceKey)
        let ownTab = workspace.catalog.space(shown)?.selectedTabID
        let windowCount = workspace.controllers.count
        let keyWindow = NSApp.keyWindow
        let wasActive = NSApp.isActive
        let visibleWindows = NSApp.windows.filter(\.isVisible).count
        let responder = window.window?.firstResponder

        // Two registered agents: Claude Code is allowed, Codex is refused.
        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("T\(Int.random(in: 100...999))", isDirectory: true)
        roots.append(folder)
        let claude = AgentRegistration(id: UUID(), kind: .claudeCode, label: "Claude Code", profileID: personal,
                                       token: AgentRegistration.makeToken(), created: Date(), groupID: nil)
        let codex = AgentRegistration(id: UUID(), kind: .codex, label: "Codex", profileID: personal,
                                      token: AgentRegistration.makeToken(), created: Date(), groupID: nil)
        let vault = MemoryAgentVault(AgentVaultState(enabled: true, registrations: [claude, codex]))
        let log = AgentActivityLog(fileURL: root.appendingPathComponent("agent-activity.jsonl"))
        let bridge = AgentBridge(vault: vault, folder: folder, log: log)
        bridges.append(bridge)
        let presenter = Presenter()
        presenter.answers["Claude Code"] = AgentConsentAnswer(scope: .ownSession, remember: true)
        bridge.presenter = presenter
        bridge.authenticate = { _ in true }
        bridge.tabLimit = 3
        // The test host starts nc here, so it stands in for Claude Code's own program.
        let host = Bundle.main.executableURL?.lastPathComponent
        bridge.expectedLauncher = { $0.kind == .claudeCode ? host : nil }
        bridge.workspace = workspace
        bridge.start()
        XCTAssertNil(bridge.problem)
        let socket = bridge.socketPath(for: claude)
        XCTAssertLessThan(socket.utf8.count, 104)
        var info = stat()
        XCTAssertEqual(lstat(socket, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600, "the socket is the owner's only")

        // The handshake, as Claude Code makes it: a discovery probe, then initialize.
        let agent = try Client(socket: socket)
        clients.append(agent)
        let discover = try await agent.reply(try agent.send("server/discover"))
        XCTAssertEqual((discover["error"] as? [String: Any])?["code"] as? Int, -32601)
        let hello = try await agent.reply(try agent.send("initialize", [
            "protocolVersion": "2025-11-25", "capabilities": [:], "clientInfo": ["name": "claude-code", "version": "2"],
        ]))
        let initialized = try XCTUnwrap(hello["result"] as? [String: Any])
        XCTAssertEqual(initialized["protocolVersion"] as? String, "2025-11-25")
        let tools = try await agent.reply(try agent.send("tools/list"))
        let names = ((tools["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        XCTAssertTrue(Set(["open_tab", "read_page", "wait_for", "screenshot", "close_tab"]).isSubset(of: names))
        XCTAssertTrue(presenter.asked.isEmpty, "nothing is asked before the first tool call")

        // The first call asks once; the owner ticks Always allow.
        let opened = try await agent.call("open_tab", ["url": base + "/form"])
        XCTAssertFalse(opened.isError, "\(opened.body)")
        XCTAssertEqual(presenter.asked.count, 1)
        XCTAssertEqual(presenter.asked.first?.clientName, "claude-code")
        XCTAssertEqual(presenter.asked.first?.canRemember, true)
        XCTAssertEqual(bridge.state.remembered.first?.launcherName, host)
        let page = try XCTUnwrap(opened.body["page"] as? String)
        var events = Set(opened.body["events"] as? [String] ?? [])

        // Reading: the outline names the fields, the password is never shown.
        let read = try await agent.call("read_page", ["page": page])
        XCTAssertFalse(read.isError, "\(read.body)")
        let outline = try XCTUnwrap(read.body["outline"] as? String)
        XCTAssertTrue(outline.contains("heading(1) \"Agent fixture\""), outline)
        XCTAssertTrue(outline.contains("textbox \"Name\" = \"Ada\""), outline)
        XCTAssertTrue(outline.contains("textbox \"Password\" [redacted, filled]"), outline)
        events.formUnion(read.body["events"] as? [String] ?? [])
        let shot = try await agent.call("screenshot", ["page": page, "width": 800])
        let picture = try XCTUnwrap(shot.image.flatMap(NSBitmapImageRep.init(data:)), "a PNG comes back")
        XCTAssertGreaterThanOrEqual(shot.body["blacked_out"] as? Int ?? 0, 2, "the password field and the frame")
        // The middle of the password field is black in the picture.
        let groupForPixel = try XCTUnwrap(bridge.state.registrations.first { $0.id == claude.id }?.groupID)
        let formView = try XCTUnwrap(workspace.agentTabs(in: .persisted(.named(profileID: personal, groupID: groupForPixel))).first?.session.webView)
        let measured = try await formView.evaluateJavaScript(
            "(() => { const r = document.getElementById('pw').getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2, innerWidth]; })()"
        )
        let box = try XCTUnwrap(measured as? [Double])
        let scale = Double(picture.pixelsWide) / box[2]
        let pixel = try XCTUnwrap(picture.colorAt(x: Int(box[0] * scale), y: Int(box[1] * scale))?.usingColorSpace(.sRGB))
        XCTAssertLessThan(pixel.redComponent + pixel.greenComponent + pixel.blueComponent, 0.1, "\(pixel)")
        events.formUnion(shot.body["events"] as? [String] ?? [])

        // A page that stops answering mid-picture gives none, and shows its secret fields
        // again once it answers, even after two pictures overlap: each show follows its late
        // hide, and only the last puts the field back (D36).
        bridge.pageAnswerLimit = 0.5
        formView.evaluateJavaScript("(() => { const end = Date.now() + 2000; while (Date.now() < end) {} })()", completionHandler: nil)
        let shots = try [1, 2].map { _ in try agent.send("tools/call", ["name": "screenshot", "arguments": ["page": page, "width": 800]]) }
        for id in shots {
            let quietShot = try await agent.result(of: id, "screenshot")
            XCTAssertEqual((quietShot.body["error"] as? [String: Any])?["code"] as? String, "unavailable", "\(quietShot.body)")
            XCTAssertNil(quietShot.image, "no picture")
        }
        bridge.pageAnswerLimit = 10
        // Queued behind both hides and both shows.
        let opacity = try await formView.evaluateJavaScript("getComputedStyle(document.getElementById('pw')).opacity") as? String
        XCTAssertEqual(opacity, "1", "the password field shows again")

        // The page's alert, download and mail link were answered without any UI.
        for _ in 0..<12 where !events.isSuperset(of: ["dialog: alert", "download_blocked", "external_blocked: mailto"]) {
            let poll = try await agent.call("wait_for", ["page": page, "text": "Agent fixture", "timeout": 1])
            events.formUnion(poll.body["events"] as? [String] ?? [])
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        XCTAssertTrue(events.isSuperset(of: ["dialog: alert", "download_blocked", "external_blocked: mailto"]), "\(events)")

        // A second tab, waited on from Rain while its own timers are throttled.
        let later = try await agent.call("open_tab", ["url": base + "/later"])
        let laterPage = try XCTUnwrap(later.body["page"] as? String)
        let ready = try await agent.call("wait_for", ["page": laterPage, "text": "Ready now", "timeout": 20])
        XCTAssertEqual(ready.body["met"] as? Bool, true, "\(ready.body)")
        let listed = try await agent.call("list_tabs")
        XCTAssertEqual((listed.body["tabs"] as? [[String: Any]])?.count, 2)
        let closed = try await agent.call("close_tab", ["page": laterPage])
        XCTAssertFalse(closed.isError)
        let stale = try await agent.call("read_page", ["page": laterPage])
        XCTAssertTrue(stale.isError)
        XCTAssertEqual((stale.body["error"] as? [String: Any])?["code"] as? String, "stale_page")
        let refused = try await agent.call("open_tab", ["url": "file:///etc/hosts"])
        XCTAssertEqual((refused.body["error"] as? [String: Any])?["code"] as? String, "refused_address")
        let made = try await agent.call("evil\nconsent allowed")
        XCTAssertEqual((made.body["error"] as? [String: Any])?["code"] as? String, "unknown_tool")

        // A tab in the agent's session that it didn't open (restored after a relaunch, or
        // loaded for the owner) becomes an agent's tab before the agent uses it.
        let agentGroup = try XCTUnwrap(bridge.state.registrations.first { $0.id == claude.id }?.groupID)
        let agentKeyEarly = SpaceKey.persisted(.named(profileID: personal, groupID: agentGroup))
        XCTAssertTrue(workspace.agentGroupIDs.contains(agentGroup))
        let restored = try workspace.catalog.newTab(in: agentKeyEarly, url: URL(string: base + "/later")!, selects: false)
        restored.session.activate()
        XCTAssertEqual(restored.session.runtime?.agentConfigured, false, "loaded the owner's way")
        let relisted = try await agent.call("list_tabs")
        let restoredPage = try XCTUnwrap((relisted.body["tabs"] as? [[String: Any]])?.last?["page"] as? String)
        _ = try await agent.call("read_page", ["page": restoredPage])
        XCTAssertEqual(restored.session.runtime?.agentConfigured, true, "rebuilt for the agent")
        XCTAssertTrue(restored.session.agentHeld)

        // The owner drags that tab into their own session: it is the owner's again.
        _ = try workspace.moveTab(restored.id, to: shown)
        XCTAssertFalse(restored.session.agentHeld)
        XCTAssertNil(restored.session.runtime, "asleep until the owner loads it their way")
        let gone = try await agent.call("read_page", ["page": restoredPage])
        XCTAssertEqual((gone.body["error"] as? [String: Any])?["code"] as? String, "stale_page", "and out of the agent's reach")
        XCTAssertEqual(window.spaceKey, shown)

        // The session holds three tabs at most here.
        for _ in 0..<2 {
            let more = try await agent.call("open_tab", ["url": base + "/later"])
            XCTAssertFalse(more.isError, "\(more.body)")
        }
        let over = try await agent.call("open_tab", ["url": base + "/later"])
        XCTAssertEqual((over.body["error"] as? [String: Any])?["code"] as? String, "tab_limit")

        // The agent's session is a real session of its own, never shown and never selected.
        let groupID = try XCTUnwrap(bridge.state.registrations.first { $0.id == claude.id }?.groupID)
        let agentKey = SpaceKey.persisted(.named(profileID: personal, groupID: groupID))
        let agentSpace = try XCTUnwrap(workspace.catalog.space(agentKey))
        XCTAssertEqual(agentSpace.name, "Claude Code")
        XCTAssertEqual(agentSpace.symbol, BrowserWorkspace.agentSessionSymbol)
        XCTAssertTrue(workspace.agentTabs(in: agentKey).allSatisfy { $0.session.agentHeld })
        XCTAssertNil(workspace.catalog.windowShowing(agentKey))
        XCTAssertEqual(window.spaceKey, shown, "the owner's window still shows its session")
        XCTAssertEqual(workspace.catalog.space(shown)?.selectedTabID, ownTab, "and its tab")
        XCTAssertEqual(workspace.controllers.count, windowCount, "no window was opened")
        XCTAssertTrue(NSApp.keyWindow === keyWindow, "no window became key")
        XCTAssertEqual(NSApp.isActive, wasActive, "Rain was not activated")
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).count, visibleWindows, "no window was ordered in")
        XCTAssertTrue(window.window?.firstResponder === responder, "the owner's window kept its first responder")
        XCTAssertNil(window.window?.attachedSheet, "and has no sheet")
        let history = try await library.history(matching: "127.0.0.1", limit: 10, profileID: personal)
        XCTAssertTrue(history.isEmpty, "an agent's pages stay out of the owner's history")

        // Claude Code connects again (a new session): remembered, so nobody is asked.
        let again = try Client(socket: socket)
        clients.append(again)
        let askedBefore = presenter.asked.count
        let status = try await again.call("status")
        XCTAssertEqual(status.body["remembered"] as? Bool, true, "\(status.body)")
        XCTAssertEqual(presenter.asked.count, askedBefore)
        again.close()

        // Codex is refused, then kept quiet.
        let other = try Client(socket: bridge.socketPath(for: codex))
        clients.append(other)
        let denied = try await other.call("status")
        XCTAssertEqual((denied.body["error"] as? [String: Any])?["code"] as? String, "denied")
        let quiet = try await other.call("status")
        XCTAssertEqual((quiet.body["error"] as? [String: Any])?["code"] as? String, "not_now")
        XCTAssertEqual(presenter.asked.count, 2, "asked once per refusal, not on every call")

        // Stop answers the call in flight and closes the socket.
        let waiting = try agent.send("tools/call", ["name": "wait_for", "arguments": ["page": page, "text": "never there", "timeout": 30]])
        try await Task.sleep(nanoseconds: 400_000_000)
        bridge.stopAll()
        let stopped = try await agent.reply(waiting, timeout: 10)
        let stoppedText = (((stopped["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(stoppedText.contains("\"stopped\""), stoppedText)
        XCTAssertTrue(bridge.admitted.isEmpty, "the grant ended")
        XCTAssertFalse(bridge.connections.values.contains { $0.registrationID == claude.id && $0.phase == .admitted }, "the connection closed")
        XCTAssertEqual(workspace.agentTabs(in: agentKey).count, 3, "the agent's tabs stay for the owner")
        XCTAssertEqual(bridge.state.remembered.first?.suspended, true, "Stop pauses Always allow")

        // The log has every call and none of the page.
        log.flush()
        let logged = try String(contentsOf: log.fileURL, encoding: .utf8)
        for word in ["open_tab", "read_page", "screenshot", "consent", "stop"] { XCTAssertTrue(logged.contains(word), word) }
        for secret in ["hunter2", "Agent fixture", "/form", "Ready now", "Ada", "evil"] { XCTAssertFalse(logged.contains(secret), secret) }
        XCTAssertTrue(logged.contains("unknown_tool"))

        // Off removes the sockets: the pasted command stops working.
        await bridge.setEnabled(false)
        XCTAssertNotEqual(lstat(socket, &info), 0)
    }

    func testAgentFillsAFormClicksAndAnswersByTrustedInputWithoutTakingFocus() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/act": """
            <!doctype html><html><head><title>Act fixture</title></head><body>
            <h1>Act fixture</h1>
            <form id=f onsubmit="event.preventDefault(); document.getElementById('out').textContent = 'Sent ' + JSON.stringify({name: n.value, note: t.value, size: s.value, agree: a.checked, rich: r.innerText.trim(), consent: consent.checked, remember: m.checked, kept: k.checked});">
            <label for=n>Name</label><input id=n>
            <label for=t>Note</label><textarea id=t></textarea>
            <label for=s>Size</label><select id=s><option value=s>Small</option><option value=l>Large</option></select>
            <label><input id=a type=checkbox> Agree</label>
            <span style="position:relative;display:inline-block;width:24px;height:24px"><svg width=24 height=24 style="position:absolute;left:0;top:0;z-index:1"><rect width=24 height=24 fill="#ccc"></rect></svg><input id=consent type=checkbox style="opacity:0;width:24px;height:24px;margin:0;display:block"></span><label for=consent><a href="/terms">Terms and conditions</a> accepted</label>
            <label><span style="position:relative;display:inline-block;width:20px;height:20px;background:#ccc"><input id=m type=checkbox style="position:absolute;left:0;top:0;opacity:0;margin:0;width:20px;height:20px"></span> Remember me</label>
            <span><button type=button aria-pressed=false>Yes</button><input type=checkbox tabindex=-1 style="display:none"></span>
            <label><input id=k type=checkbox style="position:absolute;width:1px;height:1px;margin:-1px;overflow:hidden;clip:rect(0 0 0 0)"> Keep me posted</label>
            <label><span role=checkbox aria-checked=false tabindex=0 aria-label=Newsletter>☐</span><input type=checkbox style="display:none"> Newsletter</label>
            <input type=checkbox name=trap style="position:absolute;left:-9999px;opacity:0">
            <label for=pw>Password</label><input id=pw type=password>
            <div id=r contenteditable role=textbox aria-label="Rich">old</div>
            <button id=go type=submit>Send</button>
            </form>
            <p id=out>Not sent</p>
            <button id=ask onclick="document.getElementById('asked').textContent = confirm('Really?') ? 'Answer yes' : 'Answer no'">Ask</button>
            <p id=asked>No answer</p>
            <button onclick="window.open('/popup', 'signin', 'width=400,height=300')">Open popup</button>
            <div style="position:relative;width:200px"><button>Under</button><div style="position:absolute;left:-5px;top:-5px;right:-5px;bottom:-5px;background:white"></div></div>
            <input type=date aria-label=When>
            <iframe title="Embedded" srcdoc="<p>inside</p>" width=120 height=40></iframe>
            <button onclick="(async () => { const out = []; for (const [n, f] of [['share', () => navigator.share({ title: 'x' })], ['clipboard', () => navigator.clipboard.writeText('x')], ['passkey', () => navigator.credentials.get({ publicKey: { challenge: new Uint8Array(16) } })]]) { try { await f(); out.push(n + ': allowed'); } catch (e) { out.push(n + ': ' + e.name); } } document.getElementById('sys').textContent = out.join('; '); })()">Try system</button>
            <p id=sys>Not tried</p>
            <div style="height:3000px"></div>
            <script>window.trusted = []; for (const k of ['click', 'input', 'keydown']) document.addEventListener(k, e => trusted.push(k + ':' + e.isTrusted), true);</script>
            </body></html>
            """,
            "/popup": "<!doctype html><title>Popup</title><p id=o></p><script>document.getElementById('o').textContent = (String(navigator.credentials.get).indexOf('native code') < 0 ? 'Guarded' : 'Unguarded') + ' ' + (window.opener ? 'Has opener' : 'No opener');</script>",
        ])
        let base = "http://127.0.0.1:\(server.port)"

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-act-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] }) }
        )
        workspaces.append(workspace)
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        let shown = try XCTUnwrap(window.spaceKey)
        let ownTab = workspace.catalog.space(shown)?.selectedTabID
        let keyWindow = NSApp.keyWindow
        let wasActive = NSApp.isActive
        let visibleWindows = NSApp.windows.filter(\.isVisible).count
        let responder = window.window?.firstResponder

        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("U\(Int.random(in: 100...999))", isDirectory: true)
        roots.append(folder)
        let claude = AgentRegistration(id: UUID(), kind: .claudeCode, label: "Claude Code", profileID: personal,
                                       token: AgentRegistration.makeToken(), created: Date(), groupID: nil)
        let bridge = AgentBridge(vault: MemoryAgentVault(AgentVaultState(enabled: true, registrations: [claude])), folder: folder,
                                 log: AgentActivityLog(fileURL: root.appendingPathComponent("agent-activity.jsonl")))
        bridges.append(bridge)
        let presenter = Presenter()
        presenter.answers["Claude Code"] = AgentConsentAnswer(scope: .ownSession, remember: false)
        bridge.presenter = presenter
        bridge.workspace = workspace
        bridge.start()
        let agent = try Client(socket: bridge.socketPath(for: claude))
        clients.append(agent)

        func code(_ result: (body: [String: Any], isError: Bool, image: Data?)) -> String? {
            (result.body["error"] as? [String: Any])?["code"] as? String
        }
        func handle(_ outline: String, _ role: String, _ name: String) throws -> String {
            let line = try XCTUnwrap(outline.split(separator: "\n").first { $0.contains("] \(role) \"\(name)\"") }, "\(role) \(name) in\n\(outline)")
            return String(line.dropFirst().prefix { $0 != "]" })
        }

        let opened = try await agent.call("open_tab", ["url": base + "/act"])
        let page = try XCTUnwrap(opened.body["page"] as? String, "\(opened.body)")
        let read = try await agent.call("read_page", ["page": page])
        let outline = try XCTUnwrap(read.body["outline"] as? String)

        // Typing, choosing, ticking and sending, all by real input.
        let name = try await agent.call("type", ["element": try handle(outline, "textbox", "Name"), "text": "Ada Lovelace"])
        XCTAssertEqual(name.body["verified"] as? Bool, true, "\(name.body)")
        let note = try await agent.call("type", ["element": try handle(outline, "textbox", "Note"), "text": "line one\nline two"])
        XCTAssertEqual(note.body["verified"] as? Bool, true, "\(note.body)")
        let rich = try await agent.call("type", ["element": try handle(outline, "textbox", "Rich"), "text": "Hello"])
        XCTAssertEqual(rich.body["verified"] as? Bool, true, "\(rich.body)")
        let size = try await agent.call("select_option", ["element": try handle(outline, "combobox", "Size"), "label": "Large"])
        XCTAssertEqual(size.body["chosen"] as? String, "Large", "\(size.body)")
        let agree = try await agent.call("click", ["element": try handle(outline, "checkbox", "Agree")])
        XCTAssertFalse(agree.isError, "\(agree.body)")
        // Checkboxes the page draws (a transparent input under its picture, or over it) are
        // listed by their labels and ticked, never through a link in the label; an input that
        // only mirrors another control isn't listed.
        XCTAssertTrue(outline.contains("checkbox \"Terms and conditions accepted\" [not checked]"), outline)
        XCTAssertFalse(outline.contains("] checkbox ["), "a hidden mirror input is not listed:\n\(outline)")
        let consent = try await agent.call("click", ["element": try handle(outline, "checkbox", "Terms and conditions accepted")])
        XCTAssertFalse(consent.isError, "\(consent.body)")
        let remember = try await agent.call("click", ["element": try handle(outline, "checkbox", "Remember me")])
        XCTAssertFalse(remember.isError, "\(remember.body)")
        // One clipped to a pixel is ticked through its label; a hidden input mirroring a drawn
        // role=checkbox in the same label isn't listed twice, nor is a bot trap off the page.
        let kept = try await agent.call("click", ["element": try handle(outline, "checkbox", "Keep me posted")])
        XCTAssertFalse(kept.isError, "\(kept.body)")
        XCTAssertEqual(outline.split(separator: "\n").filter { $0.contains("] checkbox ") && $0.contains("Newsletter") }.count, 1, outline)
        let picker = try await agent.call("click", ["element": try handle(outline, "textbox", "When")])
        XCTAssertEqual(code(picker), "native_ui", "a date picker would open a pop-up nobody sees")
        let date = try await agent.call("type", ["element": try handle(outline, "textbox", "When"), "text": "2026-12-01"])
        XCTAssertEqual(date.body["verified"] as? Bool, true, "a date is set, its picker never opens: \(date.body)")
        let badDate = try await agent.call("type", ["element": try handle(outline, "textbox", "When"), "text": "tomorrow"])
        XCTAssertEqual(code(badDate), "bad_value")
        let frame = try await agent.call("click", ["element": try handle(outline, "iframe", "Embedded")])
        XCTAssertEqual(code(frame), "frame_not_supported")
        let typedList = try await agent.call("type", ["element": try handle(outline, "combobox", "Size"), "text": "L"])
        XCTAssertEqual(code(typedList), "native_ui", "nor is a list focused for keys")
        let secret = try await agent.call("type", ["element": try handle(outline, "textbox", "Password"), "text": "hunter2"])
        XCTAssertTrue(secret.body["verified"] is NSNull, "a password field is written, never read back: \(secret.body)")
        // Tab from the note reaches the list; a key there would open its menu.
        _ = try await agent.call("type", ["element": try handle(outline, "textbox", "Note"), "text": "line one\nline two"])
        _ = try await agent.call("press", ["page": page, "key": "Tab"])
        let spaced = try await agent.call("press", ["page": page, "key": "Space"])
        XCTAssertEqual(code(spaced), "native_ui", "\(spaced.body)")
        let covered = try await agent.call("click", ["element": try handle(outline, "button", "Under")])
        XCTAssertEqual(code(covered), "obscured")
        let sent = try await agent.call("click", ["element": try handle(outline, "button", "Send")])
        XCTAssertFalse(sent.isError, "\(sent.body)")
        let after = try await agent.call("read_page", ["page": page])
        let text = after.body["text"] as? String ?? ""
        XCTAssertTrue(text.contains(#"Sent {"name":"Ada Lovelace","note":"line one\nline two","size":"l","agree":true,"rich":"Hello","consent":true,"remember":true,"kept":true}"#), text)
        XCTAssertTrue((after.body["outline"] as? String ?? "").contains("checkbox \"Terms and conditions accepted\" [checked]"))
        let stale = try await agent.call("click", ["element": try handle(outline, "button", "Send")])
        XCTAssertEqual(code(stale), "stale_element", "a handle from an earlier read fails")

        // A real click unlocks no system UI: sharing, the clipboard and passkeys are refused.
        let tried = try await agent.call("click", ["element": try handle(try XCTUnwrap(after.body["outline"] as? String), "button", "Try system")])
        XCTAssertFalse(tried.isError, "\(tried.body)")
        let refusedAll = try await agent.call("wait_for", ["page": page, "text": "share: NotAllowedError; clipboard: NotAllowedError; passkey: NotAllowedError", "timeout": 10])
        XCTAssertEqual(refusedAll.body["met"] as? Bool, true, "\(refusedAll.body)")

        // The page saw trusted clicks, keys and input, and the stage was never shown.
        let groupID = try XCTUnwrap(bridge.state.registrations.first?.groupID)
        let agentKey = SpaceKey.persisted(.named(profileID: personal, groupID: groupID))
        let actView = try XCTUnwrap(workspace.agentTabs(in: agentKey).first?.session.webView)
        let trusted = try await actView.evaluateJavaScript("trusted.join(' ')") as? String ?? ""
        for event in ["click:true", "input:true", "keydown:true"] { XCTAssertTrue(trusted.contains(event), trusted) }
        XCTAssertTrue(actView.window === AgentStage.shared.window)
        XCTAssertFalse(AgentStage.shared.window.isVisible, "the stage is never ordered in")
        XCTAssertGreaterThan(AgentStage.shared.window.windowNumber, 0, "the event filter has a real window to match")
        // The guards are the page's own APIs now, and the page can't put the originals back.
        let guarded = try await actView.evaluateJavaScript(
            "delete Navigator.prototype.share; [navigator.share, navigator.clipboard.writeText, navigator.credentials.get].every(f => !String(f).includes('[native code]'))"
        ) as? Bool
        XCTAssertEqual(guarded, true)

        // A confirm waits for the agent's answer.
        let outline2 = try XCTUnwrap(after.body["outline"] as? String)
        let asked = try await agent.call("click", ["element": try handle(outline2, "button", "Ask")])
        XCTAssertEqual((asked.body["dialog"] as? [String: Any])?["message"] as? String, "Really?", "\(asked.body)")
        let blocked = try await agent.call("read_page", ["page": page])
        XCTAssertEqual(code(blocked), "dialog_pending")
        let answered = try await agent.call("answer_dialog", ["page": page, "accept": true])
        XCTAssertFalse(answered.isError, "\(answered.body)")
        let yes = try await agent.call("wait_for", ["page": page, "text": "Answer yes", "timeout": 10])
        XCTAssertEqual(yes.body["met"] as? Bool, true, "\(yes.body)")

        // A sign-in style popup (window.open on a click) opens an unselected tab of the
        // agent's, with its opener.
        let read3 = try await agent.call("read_page", ["page": page])
        let outline3 = try XCTUnwrap(read3.body["outline"] as? String)
        let popped = try await agent.call("click", ["element": try handle(outline3, "button", "Open popup")])
        XCTAssertTrue((popped.body["events"] as? [String] ?? []).contains("popup_opened"), "\(popped.body)")
        let tabs = try await agent.call("list_tabs")
        let rows = tabs.body["tabs"] as? [[String: Any]] ?? []
        XCTAssertEqual(rows.count, 2)
        let popup = try XCTUnwrap(rows.first { ($0["url"] as? String)?.hasSuffix("/popup") == true }?["page"] as? String, "\(rows)")
        let opener = try await agent.call("wait_for", ["page": popup, "text": "Guarded Has opener", "timeout": 10])
        XCTAssertEqual(opener.body["met"] as? Bool, true, "\(opener.body)")
        let scrolled = try await agent.call("scroll", ["page": page, "to": "bottom"])
        XCTAssertGreaterThan(((scrolled.body["position"] as? [String: Any])?["scrollY"] as? NSNumber)?.intValue ?? 0, 0)
        let pressed = try await agent.call("press", ["page": page, "key": "Home"])
        XCTAssertFalse(pressed.isError, "\(pressed.body)")
        let refusedKey = try await agent.call("press", ["page": page, "key": "cmd+q"])
        XCTAssertEqual(code(refusedKey), "bad_arguments")

        // The owner's window, selection, key window and focus never moved.
        XCTAssertEqual(window.spaceKey, shown)
        XCTAssertEqual(workspace.catalog.space(shown)?.selectedTabID, ownTab)
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
        XCTAssertEqual(NSApp.isActive, wasActive)
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).count, visibleWindows)
        XCTAssertTrue(window.window?.firstResponder === responder)
        XCTAssertNil(window.window?.attachedSheet)

        // A reload ends the handles of the read before it.
        let lastRead = try await agent.call("read_page", ["page": page])
        let lastOutline = try XCTUnwrap(lastRead.body["outline"] as? String)
        _ = try await agent.call("navigate", ["page": page, "history": "reload"])
        let reloaded = try await agent.call("click", ["element": try handle(lastOutline, "button", "Send")])
        XCTAssertEqual(code(reloaded), "stale_element", "\(reloaded.body)")
        let fresh = try await agent.call("read_page", ["page": page])
        let freshOutline = try XCTUnwrap(fresh.body["outline"] as? String)

        // Once the owner shows the agent's session, its hands are off that tab.
        try workspace.show(space: agentKey, in: window)
        let shownTab = try XCTUnwrap(window.session.id == workspace.agentTabs(in: agentKey).first?.id ? page : nil, "the owner sees the form tab")
        let hands = try await agent.call("press", ["page": shownTab, "key": "End"])
        XCTAssertEqual(code(hands), "in_view")
        let clicked = try await agent.call("click", ["element": try handle(freshOutline, "button", "Send")])
        XCTAssertEqual(code(clicked), "in_view")
        let typed = try await agent.call("type", ["element": try handle(freshOutline, "textbox", "Name"), "text": "x"])
        XCTAssertEqual(code(typed), "in_view")

        // Release lets go of the stage.
        _ = try await agent.call("release")
        XCTAssertEqual(AgentStage.shared.parkedCount, 0)
    }

    /// mac-agent-bridge D18–D21, a long form: the agent fills what it
    /// can and hands the tab over; the owner's click puts the same live page beside their tab.
    func testAgentHandsATabToTheOwnerWhoOpensItBesideTheirWork() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/form": "<!doctype html><html><head><title>Hand fixture</title></head><body><label for=n>Name</label><input id=n><label><input type=checkbox id=c> I agree</label></body></html>",
            "/next": "<!doctype html><title>Next</title><p>next</p>",
        ])
        let base = "http://127.0.0.1:\(server.port)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-hand-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] }) }
        )
        workspaces.append(workspace)
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        let shown = try XCTUnwrap(window.spaceKey)
        let ownTab = try XCTUnwrap(workspace.catalog.space(shown)?.selectedTabID)
        let keyWindow = NSApp.keyWindow
        let wasActive = NSApp.isActive
        let visibleWindows = NSApp.windows.filter(\.isVisible).count

        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("H\(Int.random(in: 100...999))", isDirectory: true)
        roots.append(folder)
        let claude = AgentRegistration(id: UUID(), kind: .claudeCode, label: "Claude Code", profileID: personal,
                                       token: AgentRegistration.makeToken(), created: Date(), groupID: nil)
        let logURL = root.appendingPathComponent("agent-activity.jsonl")
        let bridge = AgentBridge(vault: MemoryAgentVault(AgentVaultState(enabled: true, registrations: [claude])), folder: folder,
                                 log: AgentActivityLog(fileURL: logURL))
        bridges.append(bridge)
        let presenter = Presenter()
        presenter.answers["Claude Code"] = AgentConsentAnswer(scope: .ownSession, remember: false)
        bridge.presenter = presenter
        bridge.handOverPresenter = presenter
        bridge.workspace = workspace
        bridge.start()
        let agent = try Client(socket: bridge.socketPath(for: claude))
        clients.append(agent)
        func code(_ result: (body: [String: Any], isError: Bool, image: Data?)) -> String? {
            (result.body["error"] as? [String: Any])?["code"] as? String
        }

        let opened = try await agent.call("open_tab", ["url": base + "/form"])
        let page = try XCTUnwrap(opened.body["page"] as? String, "\(opened.body)")
        let read = try await agent.call("read_page", ["page": page])
        let outline = try XCTUnwrap(read.body["outline"] as? String)
        let nameLine = try XCTUnwrap(outline.split(separator: "\n").first { $0.contains("] textbox \"Name\"") }, outline)
        let name = String(nameLine.dropFirst().prefix { $0 != "]" })
        let typed = try await agent.call("type", ["element": name, "text": "Ada"])
        XCTAssertEqual(typed.body["verified"] as? Bool, true, "\(typed.body)")
        let groupID = try XCTUnwrap(bridge.state.registrations.first?.groupID)
        let agentKey = SpaceKey.persisted(.named(profileID: personal, groupID: groupID))
        let tab = try XCTUnwrap(workspace.agentTabs(in: agentKey).first)
        let view = try XCTUnwrap(tab.session.webView)
        XCTAssertTrue(view.window === AgentStage.shared.window)

        // The agent hands it over: its access ends at once, even for a wait already running,
        // the owner is told, and nothing moves.
        let waiting = try agent.send("tools/call", ["name": "wait_for", "arguments": ["page": page, "text": "never there", "timeout": 30]])
        try await Task.sleep(nanoseconds: 400_000_000)
        let handed = try await agent.call("hand_over", ["page": page, "reason": "help", "note": "Tick \u{202E}the\n“consent” box"])
        XCTAssertEqual(handed.body["state"] as? String, "waiting", "\(handed.body)")
        let offer = try XCTUnwrap(presenter.offers.first)
        XCTAssertEqual(offer.note, "Tick the 'consent' box", "the note is plain text on one line, no direction marks or double quotes")
        let waited = try await agent.reply(waiting, timeout: 10)
        let waitedText = (((waited["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        XCTAssertTrue(waitedText.contains("handed_over"), waitedText)
        XCTAssertEqual(offer.host, "127.0.0.1")
        XCTAssertNil(view.window, "the page left the stage")
        let readAgain = try await agent.call("read_page", ["page": page])
        XCTAssertEqual(code(readAgain), "handed_over")
        let typedAgain = try await agent.call("type", ["element": name, "text": "Eve"])
        XCTAssertEqual(code(typedAgain), "handed_over")
        let again = try await agent.call("hand_over", ["page": page, "reason": "finished"])
        XCTAssertEqual(code(again), "handed_over")
        let listed = try await agent.call("list_tabs")
        XCTAssertEqual((listed.body["tabs"] as? [Any])?.count, 0)
        XCTAssertEqual(window.spaceKey, shown)
        XCTAssertEqual(workspace.catalog.space(shown)?.selectedTabID, ownTab)
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
        XCTAssertEqual(NSApp.isActive, wasActive)
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).count, visibleWindows)
        XCTAssertEqual(bridge.waitingHandOvers.count, 1, "it waits under Pages for You")

        // Open Beside: the same live page, with what the agent typed, is the active pane
        // beside the owner's tab, and the owner's tab now.
        try XCTUnwrap(presenter.offerAnswers.first)(true)
        XCTAssertEqual(workspace.spaceKey(containing: tab.id), shown)
        XCTAssertEqual(Set(try XCTUnwrap(window.currentSplit).tabIDs), [ownTab, tab.id])
        XCTAssertEqual(window.session.id, tab.id, "the handed pane is active")
        XCTAssertTrue(tab.session.webView === view, "never reloaded: the same web view")
        let value = try await view.evaluateJavaScript("document.getElementById('n').value") as? String
        XCTAssertEqual(value, "Ada")
        XCTAssertFalse(tab.session.agentHeld)
        let runtime = try XCTUnwrap(tab.session.runtime)
        XCTAssertFalse(runtime.agentConfigured)
        XCTAssertTrue(runtime.handedFromAgent)
        XCTAssertNotNil(runtime.passwordPage, "AutoFill is on")
        XCTAssertFalse(view.configuration.userContentController.userScripts.contains { $0.source == AgentPageScripts.guards })
        XCTAssertTrue(bridge.waitingHandOvers.isEmpty)
        let afterOpen = try await agent.call("read_page", ["page": page])
        XCTAssertEqual(code(afterOpen), "handed_over")
        let status = try await agent.call("status")
        XCTAssertEqual((status.body["hand_overs"] as? [[String: Any]])?.first?["state"] as? String, "opened", "\(status.body)")

        // Its next page is an ordinary page: no guards.
        tab.session.enqueueLoad(try XCTUnwrap(URL(string: base + "/next")))
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, view.url?.path != "/next" || view.isLoading { try await Task.sleep(nanoseconds: 100_000_000) }
        let native = try await view.evaluateJavaScript("String(navigator.credentials.get).includes('[native code]')") as? Bool
        XCTAssertEqual(native, true)

        // The log has the hand-over and its opening, never the note.
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logged.contains("\"hand_over\"") && logged.contains("handover_opened"), logged)
        XCTAssertFalse(logged.contains("consent box"))
    }

    /// mac-agent-bridge D22–D27: an agent the owner lets use their tabs reads them, and
    /// acts in one they aren't looking at by script events that can raise nothing; the
    /// owner's window, selection and focus never move, and their page never reloads.
    func testAgentWorksInTheOwnersTabsWithoutMovingThemOrRaisingAnything() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/a": "<!doctype html><title>Owner A</title><h1>Owner A</h1>",
            "/c": "<!doctype html><title>Owner C</title><p>asleep</p>",
            "/d": "<!doctype html><title>Owner D</title><label for=note>Note</label><input id=note>",
            "/b": """
            <!doctype html><html><head><title>Owner B</title></head><body>
            <label for=draft>Draft</label><input id=draft>
            <label for=msg>Message</label><input id=msg>
            <div id=composer contenteditable role=textbox aria-label="Composer"></div>
            <button onclick="tryAll(event)">Try everything</button>
            <p id=out>Not tried</p>
            <script>
            document.getElementById('draft').value = 'Owner draft';
            window.loads = (window.loads || 0) + 1;
            function tryAll(e) {
              var out = ['trusted:' + e.isTrusted, 'active:' + (navigator.userActivation ? navigator.userActivation.isActive : 'na'),
                         'popup:' + !!window.open('/a')];
              alert('hi');
              out.push('confirm:' + confirm('sure?'));
              navigator.clipboard.writeText('x').then(function () { out.push('clip:allowed'); done(); }, function (err) { out.push('clip:' + err.name); done(); });
              function done() {
                document.getElementById('out').textContent = out.join(' ');
                setTimeout(function () { location.href = 'http://localhost:' + location.port + '/a'; }, 50);
              }
            }
            </script></body></html>
            """,
        ])
        let base = "http://127.0.0.1:\(server.port)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-mine-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] }) }
        )
        workspaces.append(workspace)
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        let shown = try XCTUnwrap(window.spaceKey)
        // The owner's tabs: A on screen, B and D loaded in the background, C asleep.
        let tabA = try XCTUnwrap(workspace.catalog.space(shown)?.tabs.first)
        tabA.session.enqueueLoad(try XCTUnwrap(URL(string: base + "/a")))
        let tabB = try workspace.catalog.newTab(in: shown, url: try XCTUnwrap(URL(string: base + "/b")), selects: false)
        workspace.bind(tabB.session)
        tabB.session.activate()
        let tabC = try workspace.catalog.newTab(in: shown, url: try XCTUnwrap(URL(string: base + "/c")), selects: false)
        workspace.bind(tabC.session)
        let tabD = try workspace.catalog.newTab(in: shown, url: try XCTUnwrap(URL(string: base + "/d")), selects: false)
        workspace.bind(tabD.session)
        tabD.session.activate()
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, tabB.session.webView?.isLoading != false || tabD.session.webView?.isLoading != false
            || tabA.session.webView?.url?.path != "/a" || tabA.session.webView?.isLoading != false {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let viewB = try XCTUnwrap(tabB.session.webView)
        let runtimeB = try XCTUnwrap(tabB.session.runtime)
        XCTAssertNil(viewB.superview)
        XCTAssertFalse(tabC.isLoaded)
        let keyWindow = NSApp.keyWindow
        let wasActive = NSApp.isActive
        let visibleWindows = NSApp.windows.filter(\.isVisible).count
        let spaceCount = workspace.catalog.orderedSpaces().count

        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("M\(Int.random(in: 100...999))", isDirectory: true)
        roots.append(folder)
        let claude = AgentRegistration(id: UUID(), kind: .claudeCode, label: "Claude Code", profileID: personal,
                                       token: AgentRegistration.makeToken(), created: Date(), groupID: nil)
        let logURL = root.appendingPathComponent("agent-activity.jsonl")
        let bridge = AgentBridge(vault: MemoryAgentVault(AgentVaultState(enabled: true, registrations: [claude])), folder: folder,
                                 log: AgentActivityLog(fileURL: logURL))
        bridges.append(bridge)
        let presenter = Presenter()
        presenter.answers["Claude Code"] = AgentConsentAnswer(scope: .ownSession, remember: false)
        bridge.presenter = presenter
        bridge.workspace = workspace
        bridge.start()
        let agent = try Client(socket: bridge.socketPath(for: claude))
        clients.append(agent)
        func code(_ result: (body: [String: Any], isError: Bool, image: Data?)) -> String? {
            (result.body["error"] as? [String: Any])?["code"] as? String
        }
        func handle(_ outline: String, _ role: String, _ name: String) throws -> String {
            let line = try XCTUnwrap(outline.split(separator: "\n").first { $0.contains("] \(role) \"\(name)\"") }, "\(role) \(name) in\n\(outline)")
            return String(line.dropFirst().prefix { $0 != "]" })
        }

        // Allowed only its own session: the owner's sessions are out of reach until the owner says.
        let own = try await agent.call("list_sessions")
        XCTAssertEqual((own.body["sessions"] as? [[String: Any]])?.count, 1, "\(own.body)")
        presenter.answers["Claude Code"] = AgentConsentAnswer(scope: .myTabs, remember: false)
        let asked = try await agent.call("request_my_tabs")
        XCTAssertFalse(asked.isError, "\(asked.body)")
        XCTAssertEqual(presenter.asked.last?.upgrade, true)
        let sessions = try await agent.call("list_sessions")
        let rows = try XCTUnwrap(sessions.body["sessions"] as? [[String: Any]])
        let ownerRow = try XCTUnwrap(rows.first { $0["mine"] as? Bool == false && $0["on_screen"] as? Bool == true }, "\(rows)")
        let ownerSession = try XCTUnwrap(ownerRow["session"] as? String)
        XCTAssertFalse(rows.contains { ($0["name"] as? String) == "Claude Code" && $0["mine"] as? Bool == false }, "another agent's session is never the owner's")

        // Listed: A on screen, B in the background, C asleep.
        let listed = try await agent.call("list_tabs", ["session": ownerSession])
        let tabs = try XCTUnwrap(listed.body["tabs"] as? [[String: Any]], "\(listed.body)")
        func row(_ path: String) throws -> [String: Any] {
            try XCTUnwrap(tabs.first { ($0["url"] as? String)?.hasSuffix(path) == true }, "\(path) in \(tabs)")
        }
        let pageA = try XCTUnwrap(try row("/a")["page"] as? String)
        let pageB = try XCTUnwrap(try row("/b")["page"] as? String)
        let pageC = try XCTUnwrap(try row("/c")["page"] as? String)
        XCTAssertEqual(try row("/a")["on_screen"] as? Bool, true)
        XCTAssertEqual(try row("/b")["on_screen"] as? Bool, false)
        XCTAssertEqual(try row("/c")["asleep"] as? Bool, true)

        // Reading: A and B, never waking C; A on screen takes no input.
        let readA = try await agent.call("read_page", ["page": pageA])
        XCTAssertTrue((readA.body["outline"] as? String ?? "").contains("Owner A"), "\(readA.body)")
        let asleep = try await agent.call("read_page", ["page": pageC])
        XCTAssertEqual(code(asleep), "asleep")
        XCTAssertFalse(tabC.isLoaded, "never woken")
        let picture = try await agent.call("screenshot", ["page": pageB])
        XCTAssertNotNil(picture.image, "\(picture.body)")
        let readB = try await agent.call("read_page", ["page": pageB])
        let outline = try XCTUnwrap(readB.body["outline"] as? String)
        let headingA = try XCTUnwrap(readA.body["outline"] as? String)
        let onScreen = try await agent.call("click", ["element": try handle(headingA, "heading(1)", "Owner A")])
        XCTAssertEqual(code(onScreen), "in_view")

        // Acting in B, in the background, by script events.
        let typed = try await agent.call("type", ["element": try handle(outline, "textbox", "Message"), "text": "Hello from the agent"])
        XCTAssertEqual(typed.body["verified"] as? Bool, true, "\(typed.body)")
        let composed = try await agent.call("type", ["element": try handle(outline, "textbox", "Composer"), "text": "Draft reply"])
        XCTAssertEqual(composed.body["verified"] as? Bool, true, "\(composed.body)")
        let clicked = try await agent.call("click", ["element": try handle(outline, "button", "Try everything")])
        XCTAssertFalse(clicked.isError, "\(clicked.body)")
        var events = clicked.body["events"] as? [String] ?? []
        var tried = ""
        for _ in 0..<40 where !tried.contains("clip:") || !events.contains(where: { $0.hasPrefix("navigation_blocked") }) {
            try await Task.sleep(nanoseconds: 100_000_000)
            let read = try await agent.call("read_page", ["page": pageB])
            events += read.body["events"] as? [String] ?? []
            tried = read.body["text"] as? String ?? ""
        }
        XCTAssertTrue(tried.contains("trusted:false active:false popup:false"), "no gesture, no window: \(tried)")
        XCTAssertTrue(tried.contains("confirm:false"), tried)
        XCTAssertTrue(tried.contains("clip:NotAllowedError"), "the clipboard refuses itself: \(tried)")
        for event in ["dialog: alert", "dialog_cancelled: confirm"] { XCTAssertTrue(events.contains(event), "\(event) in \(events)") }
        XCTAssertTrue(events.contains { $0.hasPrefix("navigation_blocked") }, "the jump to another site is cancelled: \(events)")
        let values = try await viewB.evaluateJavaScript("[document.getElementById('draft').value, document.getElementById('msg').value, loads, location.pathname].join('|')") as? String
        XCTAssertEqual(values, "Owner draft|Hello from the agent|1|/b", "the owner's draft and page stay")
        XCTAssertNil(viewB.superview, "never moved")
        XCTAssertTrue(tabB.session.runtime === runtimeB, "never rebuilt")
        XCTAssertFalse(tabB.session.agentHeld)

        // Never: navigate, close, keys, dialogs or hand-over in the owner's tabs.
        for (tool, arguments) in [("navigate", ["page": pageB, "url": base + "/a"]), ("close_tab", ["page": pageB]),
                                  ("press", ["page": pageB, "key": "Enter"]), ("hand_over", ["page": pageB, "reason": "finished"])] as [(String, [String: Any])] {
            let refused = try await agent.call(tool, arguments)
            XCTAssertEqual(code(refused), "not_yours", tool)
        }

        // A page stuck in a loop never answers Rain's script call: the action answers
        // `unavailable` after 10 s instead of holding the agent's call and input turn.
        let pageD = try XCTUnwrap(try row("/d")["page"] as? String)
        let readD = try await agent.call("read_page", ["page": pageD])
        let note = try handle(try XCTUnwrap(readD.body["outline"] as? String, "\(readD.body)"), "textbox", "Note")
        try XCTUnwrap(tabD.session.webView).evaluateJavaScript("for (;;) {}", completionHandler: nil)
        let stuckAt = Date()
        let stuck = try await agent.call("type", ["element": note, "text": "late"])
        let waited = Date().timeIntervalSince(stuckAt)
        XCTAssertEqual(code(stuck), "unavailable", "\(stuck.body)")
        // D25's words are the contract.
        XCTAssertEqual((stuck.body["error"] as? [String: Any])?["message"] as? String,
                       "The owner's page didn't answer within 10 s; the action may still happen.", "\(stuck.body)")
        XCTAssertEqual((stuck.body["error"] as? [String: Any])?["hint"] as? String, "read_page to see what happened before trying again.")
        XCTAssertTrue((9...20).contains(waited), "answered after \(waited) s")
        let released = try await agent.call("click", ["element": try handle(headingA, "heading(1)", "Owner A")])
        XCTAssertEqual(code(released), "in_view", "the input turn is free again")
        // Every other call on that page answers too, here by a shorter limit (D36): reading,
        // the picture, a wait for text to go (never "gone" for a page that doesn't answer),
        // and a scroll by element (the input turn) and by offset.
        bridge.pageAnswerLimit = 1
        for (tool, arguments, expected, phrase) in [
            ("read_page", ["page": pageD], "unavailable", "busy or stuck"),
            ("screenshot", ["page": pageD], "unavailable", "busy or stuck"),
            ("wait_for", ["page": pageD, "text": "Owner D", "gone": true, "timeout": 1], "timeout", "stopped answering"),
            ("scroll", ["element": note], "unavailable", "may still happen"),
            ("scroll", ["page": pageD, "dy": 200], "unavailable", "may still happen"),
        ] as [(String, [String: Any], String, String)] {
            let asked = Date()
            let answer = try await agent.call(tool, arguments)
            let error = answer.body["error"] as? [String: Any] ?? [:]
            XCTAssertEqual(error["code"] as? String, expected, "\(tool): \(answer.body)")
            XCTAssertTrue("\(error["message"] ?? "") \(error["hint"] ?? "")".contains(phrase), "\(tool): \(answer.body)")
            XCTAssertNil(answer.image, tool)
            XCTAssertLessThan(Date().timeIntervalSince(asked), 5, tool)
        }
        bridge.pageAnswerLimit = 10
        let freeAgain = try await agent.call("click", ["element": try handle(headingA, "heading(1)", "Owner A")])
        XCTAssertEqual(code(freeAgain), "in_view", "the input turn is free again")

        // New for the owner: a sleeping tab in their session, and a session; nothing shown.
        let added = try await agent.call("open_tab", ["url": base + "/c", "session": ownerSession])
        XCTAssertEqual(added.body["asleep"] as? Bool, true, "\(added.body)")
        let made = try await agent.call("create_session", ["name": "Research", "urls": [base + "/a", base + "/c"]])
        XCTAssertEqual((made.body["pages"] as? [String])?.count, 2, "\(made.body)")
        let research = try XCTUnwrap(workspace.catalog.orderedSpaces().first { $0.name == "Research" })
        XCTAssertTrue(research.tabs.allSatisfy { !$0.isLoaded })
        XCTAssertEqual(workspace.catalog.orderedSpaces().count, spaceCount + 2, "the agent's own session and Research")

        // The owner's window, selection and focus never moved.
        XCTAssertEqual(window.spaceKey, shown)
        XCTAssertEqual(workspace.catalog.space(shown)?.selectedTabID, tabA.id)
        XCTAssertTrue(NSApp.keyWindow === keyWindow)
        XCTAssertEqual(NSApp.isActive, wasActive)
        XCTAssertEqual(NSApp.windows.filter(\.isVisible).count, visibleWindows)

        // Once the owner looks at B, the agent's hands are off it, and the page is theirs
        // again: the touch window ended when the tab was shown.
        XCTAssertNotNil(tabB.session.agentTouch)
        try workspace.selectTab(tabB.id)
        let watched = try await agent.call("type", ["element": try handle(outline, "textbox", "Message"), "text": "x"])
        XCTAssertEqual(code(watched), "in_view")
        XCTAssertNil(tabB.session.agentTouch, "the owner showing the tab ended the touch window")

        // Limit to Its Own Session takes the owner's tabs back without a Stop.
        let connection = try XCTUnwrap(bridge.admitted.first)
        bridge.limitToOwnSession(connection.id)
        let limited = try await agent.call("list_tabs", ["session": ownerSession])
        XCTAssertEqual(code(limited), "scope")
        let again = try await agent.call("request_my_tabs")
        XCTAssertEqual(code(again), "not_now", "Limit counts as a no: the question can't come straight back")
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(logged.contains("Hello from the agent") || logged.contains("Owner draft"))
    }

    /// The test kit's boundary (D29): only this Mac's addresses, however they are written.
    func testLocalRuleAdmitsOnlyThisMacsAddresses() {
        let extra = ["myapp.internal", "*.dev.example"]
        for text in ["http://localhost:4317/", "https://LOCALHOST.:3000", "http://app.localhost", "http://shop.test/x",
                     "http://127.0.0.1:8080", "http://[::1]:5173/", "http://[0:0:0:0:0:0:0:1]/",
                     "http://myapp.internal:9000", "http://api.dev.example"] {
            XCTAssertTrue(AgentTestOrigins.isLocal(URL(string: text), extra: extra), text)
        }
        for text in ["https://example.com", "http://127.5.6.7", "http://localhost.evil.com", "http://evil-localhost", "http://test", "http://0.0.0.0:3000",
                     "http://[::ffff:127.0.0.1]/", "http://127.1/", "http://0177.0.0.1/", "http://0x7f.0.0.1/", "http://user:pw@localhost/",
                     "ftp://localhost/", "http://192.168.1.10/", "http://other.internal", "http://dev.example", "about:blank"] {
            XCTAssertFalse(AgentTestOrigins.isLocal(URL(string: text), extra: extra), text)
        }
        XCTAssertEqual(AgentTestOrigins.pattern(from: " *.Dev.Example. "), "*.dev.example")
        XCTAssertEqual(AgentTestOrigins.pattern(from: "192.168.1.20"), "192.168.1.20")
        for bad in ["*.com", "*.co.uk", "http://x", "x:80", "x/y", "*", "", "-a.b", "*.test"] where bad != "*.test" {
            XCTAssertNil(AgentTestOrigins.pattern(from: bad), bad)
        }
        XCTAssertEqual(AgentRules.loggedHost(URL(string: "http://127.0.0.1:4317/a?b=c")), "127.0.0.1:4317", "two dev servers differ by port")
    }

    /// The keychain boundary (D2, D37): Rain Dev uses only its own group and never the one the
    /// daily Rain shares with Rain for iOS; no other build takes Rain Dev's group. The agent vault
    /// and saved passwords choose alike, except for the password store's old fallback.
    func testOnlyRainDevUsesItsOwnKeychainGroupAndNoBuildFallsBackToAnother() {
        typealias Signed = KeychainAccessGroup.Signed
        let daily = "T1.hehe.software.rain.shared", dev = "T1.hehe.software.rain.dev"
        let cases: [(Signed, String?, String)] = [
            (Signed(groups: [daily], applicationIdentifier: "T1.hehe.software.rain"), daily, "the daily Rain"),
            (Signed(groups: [dev], applicationIdentifier: "T1.hehe.software.rain.dev"), dev, "Rain Dev"),
            (Signed(groups: [daily, dev], applicationIdentifier: "T1.hehe.software.rain.dev"), dev, "Rain Dev never picks the daily group"),
            (Signed(groups: [daily], applicationIdentifier: "T1.hehe.software.rain.dev"), nil, "Rain Dev signed with only the daily group"),
            (Signed(groups: [], applicationIdentifier: "T1.hehe.software.rain.dev"), nil, "Rain Dev with no group never names the daily one"),
            (Signed(groups: ["T1.*"], applicationIdentifier: "T1.hehe.software.rain.dev"), nil, "a wildcard is not Rain Dev's group"),
            (Signed(groups: ["T2.hehe.software.rain.dev"], applicationIdentifier: "T1.hehe.software.rain.dev"), nil, "another team's group"),
            (Signed(groups: [dev], applicationIdentifier: "T1.hehe.software.rain"), nil, "the daily Rain never picks Rain Dev's group"),
            (Signed(groups: [dev], applicationIdentifier: nil), nil, "unprovisioned builds never pick Rain Dev's group"),
            (Signed(groups: [dev], applicationIdentifier: "T1.hehe.software.rain.dev.evil"), nil, "a longer ID is not Rain Dev"),
            (Signed(groups: [dev], applicationIdentifier: ".hehe.software.rain.dev"), nil, "no team"),
            (Signed(groups: [], applicationIdentifier: nil), nil, "the test host has no group"),
        ]
        for (signed, expected, why) in cases {
            XCTAssertEqual(KeychainAccessGroup.choose(signed), expected, why)
            XCTAssertEqual(KeychainAccessGroup.forPasswords(signed), expected, "passwords: " + why)
        }
        XCTAssertEqual(KeychainAccessGroup.forPasswords(Signed(groups: [], applicationIdentifier: "T1.hehe.software.rain")), daily,
                       "outside Rain Dev, the password store's old fallback stays")
        XCTAssertNil(KeychainAccessGroup.choose(Signed(groups: [], applicationIdentifier: "T1.hehe.software.rain")), "the vault has none")

        // The session-state key's group (mac-session-state-at-rest D1): exactly the daily Rain's
        // own forms group, Rain Dev's own group, and nothing for any other build.
        let forms = "T1.hehe.software.rain.forms"
        let formCases: [(Signed, String?, String)] = [
            (Signed(groups: [daily, forms], applicationIdentifier: "T1.hehe.software.rain"), forms, "the daily Rain"),
            (Signed(groups: [daily], applicationIdentifier: "T1.hehe.software.rain"), nil, "never the group Rain for iOS shares"),
            (Signed(groups: [dev], applicationIdentifier: "T1.hehe.software.rain.dev"), dev, "Rain Dev keeps its own"),
            (Signed(groups: [dev, forms], applicationIdentifier: "T1.hehe.software.rain.dev"), dev, "Rain Dev never takes the daily one"),
            (Signed(groups: [daily, forms], applicationIdentifier: "T1.hehe.software.rain.mac.debug"), nil, "a debug-signed provider or direct build"),
            (Signed(groups: ["T2.hehe.software.rain.forms"], applicationIdentifier: "T1.hehe.software.rain"), nil, "another team's group"),
            (Signed(groups: ["T1.*"], applicationIdentifier: "T1.hehe.software.rain"), nil, "a wildcard is not the group"),
            (Signed(groups: [], applicationIdentifier: nil), nil, "the test host has no group"),
        ]
        for (signed, expected, why) in formCases {
            XCTAssertEqual(KeychainAccessGroup.forForms(signed), expected, "forms: " + why)
        }
        let shipping = Signed(groups: [daily, forms], applicationIdentifier: "T1.hehe.software.rain")
        XCTAssertEqual(KeychainAccessGroup.choose(shipping), daily, "the vault and passwords keep the shared group")
        XCTAssertEqual(KeychainAccessGroup.forPasswords(shipping), daily)
    }

    func testTrustRulesRememberOnlyTheAgentsOwnProgramAcrossUpdates() {
        let registration = AgentRegistration(id: UUID(), kind: .claudeCode, label: "Claude Code", profileID: UUID(),
                                             token: "t", created: Date(), groupID: nil)
        func peer(_ path: String, nc: Bool = true, uid: UInt32 = getuid()) -> AgentPeer {
            AgentPeer(pid: 2, uid: uid, clientIsAppleNC: nc, parentPID: 1, parentUID: uid, parentPath: path, parentStarted: 1)
        }
        let installed = peer("/opt/homebrew/Caskroom/claude-code@latest/2.1.322/claude")
        let root = try? XCTUnwrap(AgentIdentity.installRoot(for: installed, launcher: "claude"))
        XCTAssertEqual(root, "/opt/homebrew/Caskroom/claude-code@latest/*/claude")
        let remembered = RememberedAgent(registrationID: registration.id, launcherName: "claude", installRoot: root ?? "",
                                         uid: getuid(), granted: Date(), lastUsed: Date())
        XCTAssertTrue(AgentIdentity.admits(peer("/opt/homebrew/Caskroom/claude-code@latest/2.2.0/claude"), as: remembered, for: registration, launcher: "claude"), "an update keeps trust")
        XCTAssertFalse(AgentIdentity.admits(peer("/tmp/x/2.2.0/claude"), as: remembered, for: registration, launcher: "claude"), "another install asks again")
        XCTAssertFalse(AgentIdentity.admits(peer("/opt/homebrew/Caskroom/claude-code@latest/2.2.0/claude", nc: false), as: remembered, for: registration, launcher: "claude"), "only Apple's nc")
        XCTAssertFalse(AgentIdentity.admits(peer("/opt/homebrew/Caskroom/claude-code@latest/2.2.0/claude", uid: getuid() + 1), as: remembered, for: registration, launcher: "claude"))
        XCTAssertNil(AgentIdentity.installRoot(for: peer("/bin/zsh"), launcher: "zsh"), "a shell is never remembered")
        let desktop = peer("/Users/u/Library/Application Support/Claude/claude-code/2.1.328/c141a31688d6/claude.app/Contents/MacOS/claude")
        let desktopRoot = AgentIdentity.installRoot(for: desktop, launcher: "claude") ?? ""
        XCTAssertTrue(AgentIdentity.matches(root: desktopRoot, path: "/Users/u/Library/Application Support/Claude/claude-code/2.1.400/0badc0ffee99/claude.app/Contents/MacOS/claude"))
        let other = AgentRegistration(id: UUID(), kind: .other, label: "Mine", profileID: UUID(), token: "t", created: Date(), groupID: nil)
        XCTAssertNil(AgentIdentity.installRoot(for: installed, launcher: other.kind.launcher), "Other agents are never remembered")

        var aged = remembered
        XCTAssertFalse(aged.admits(at: Date().addingTimeInterval(RememberedAgent.idleLimit + 1)), "seven days unused")
        aged.lastUsed = Date().addingTimeInterval(RememberedAgent.lifetime)
        XCTAssertFalse(aged.admits(at: Date().addingTimeInterval(RememberedAgent.lifetime + 1)), "thirty days after the grant")
        aged = remembered
        aged.suspended = true
        XCTAssertFalse(aged.admits(at: Date()), "Stop suspends it")

        XCTAssertEqual(AgentRules.url("https://a.test/cb?code=abc&state=1#access_token=xyz"), "https://a.test/cb?code=redacted&state=1#access_token=redacted")
        XCTAssertEqual(AgentRules.url("https://me:pw@a.test/x"), "https://a.test/x")

        // The switch fails closed: a vault that can't be read means off, and turning off
        // holds even when the keychain refuses to write it.
        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("V\(Int.random(in: 100...999))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let failing = MemoryAgentVault(AgentVaultState(enabled: true, registrations: [registration]))
        failing.failure = .keychain(errSecMissingEntitlement)
        let closed = AgentBridge(vault: failing, folder: folder, log: AgentActivityLog(fileURL: folder.appendingPathComponent("log.jsonl")))
        closed.start()
        XCTAssertFalse(closed.isEnabled)
        XCTAssertNotNil(closed.problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: closed.socketPath(for: registration)))
        failing.failure = nil
        let open = AgentBridge(vault: failing, folder: folder, log: AgentActivityLog(fileURL: folder.appendingPathComponent("log.jsonl")))
        open.start()
        XCTAssertTrue(open.isEnabled)
        failing.failure = .keychain(errSecInteractionNotAllowed)
        let off = expectation(description: "off")
        Task { @MainActor in
            await open.setEnabled(false)
            off.fulfill()
        }
        wait(for: [off], timeout: 5)
        XCTAssertFalse(open.isEnabled, "off in memory even though the keychain refused")
        XCTAssertNotNil(open.problem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: open.socketPath(for: registration)))
        failing.failure = nil
        XCTAssertTrue(failing.state.enabled, "the keychain still says on")
        let relaunched = AgentBridge(vault: failing, folder: folder, log: AgentActivityLog(fileURL: folder.appendingPathComponent("log.jsonl")))
        relaunched.start()
        XCTAssertFalse(relaunched.isEnabled, "the refused off still holds after a relaunch")
        XCTAssertFalse(failing.state.enabled, "and reaches the keychain once it can")
        XCTAssertNil(AgentRules.address("javascript:alert(1)"))
        XCTAssertNil(AgentRules.address("https://user:pw@a.test/"))
        XCTAssertEqual(AgentRules.address("a.test/x")?.absoluteString, "https://a.test/x")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 80, height: 30))
        window.contentView?.addSubview(button)
        XCTAssertFalse(AgentRules.isClick(nil, on: button, in: window, after: 0), "a press through Accessibility has no mouse event")
        let click = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 5,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        XCTAssertTrue(AgentRules.isClick(click, on: button, in: window, after: 1))
        XCTAssertFalse(AgentRules.isClick(click, on: button, in: window, after: 6), "a click from before the panel settled")
    }

    /// mac-agent-bridge D28–D35, an agent tests a local app in
    /// Rain the way it would with Puppeteer, with no Chrome. It loads the app in a test tab
    /// (a throwaway store, local origins only), waits on selectors, clicks one that starts an
    /// animation frame loop and a transition (which only finish because the page renders),
    /// types, asserts with page scripts, reads console errors and requests, takes a picture,
    /// and is refused everywhere the kit must not reach. The owner's focus never moves.
    func testAgentTestsALocalAppInAThrowawayTestTabWithoutChrome() async throws {
        let server = try PlaylistFixtureServer()
        servers.append(server)
        server.setRoutes([
            "/app": """
            <!doctype html><html><head><title>Kit app</title><style>
            body { margin: 0; background: #fff; }
            #box { position: absolute; left: 0; top: 200px; width: 60px; height: 60px; background: rgb(255, 0, 0); transition: transform 300ms linear; }
            #box.moved { transform: translateX(400px); }
            </style></head><body>
            <h1>Kit app</h1>
            <button id=toggle>Open panel</button>
            <p id=panel>Panel closed</p>
            <input id=name aria-label=Name>
            <ul><li>one</li><li>two</li><li>three</li></ul>
            <a id=more href="/api/data" target="_blank">More</a>
            <div id=box></div>
            <img src="/missing.png" width=1 height=1 alt="">
            <script>
            window.appState = { clicks: 0 };
            document.cookie = 'kit_cookie=1; path=/';
            console.log('app ready');
            console.error('bad thing happened');
            Promise.reject(new Error('rejected on purpose'));
            fetch('/api/data').then(function (r) { return r.json(); }).then(function (d) { window.appState.data = d.items; });
            fetch('/api/missing');
            document.getElementById('toggle').addEventListener('click', function () {
              window.appState.clicks += 1;
              // A tween on animation frames, as GSAP runs one: it ends only if the page renders.
              var start = null;
              function step(t) {
                if (start === null) start = t;
                if (t - start < 250) { requestAnimationFrame(step); return; }
                document.getElementById('panel').textContent = 'Panel open';
              }
              requestAnimationFrame(step);
              var box = document.getElementById('box');
              box.addEventListener('transitionend', function () { box.classList.add('done'); });
              box.classList.add('moved');
            });
            </script></body></html>
            """,
        ])
        server.serveRoute(path: "/api/data", body: #"{"items":[1,2,3]}"#, contentType: "application/json")
        server.redirect("/away", to: "http://localhost:\(server.port)/elsewhere")
        let base = "http://127.0.0.1:\(server.port)"
        let elsewhere = "http://localhost:\(server.port)/elsewhere"

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-kit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        let library = BrowserLibraryController(fileURL: root.appendingPathComponent("library.sqlite"))
        await library.start()
        let workspace = BrowserWorkspace(
            library: library,
            sessionFactory: { id, url in BrowserSession(id: id, committedURL: url, rulesLoader: { _ in [] }) }
        )
        workspaces.append(workspace)
        let window = try workspace.newWindow()
        let personal = BrowserProfile.personalID
        let keyWindow = NSApp.keyWindow
        let mainWindow = NSApp.mainWindow
        let wasActive = NSApp.isActive
        let visibleWindows = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        let responder = window.window?.firstResponder

        let folder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("K\(Int.random(in: 100...999))", isDirectory: true)
        roots.append(folder)
        let claude = AgentRegistration(id: UUID(), kind: .claudeCode, label: "Claude Code", profileID: personal,
                                       token: AgentRegistration.makeToken(), created: Date(), groupID: nil)
        let log = AgentActivityLog(fileURL: root.appendingPathComponent("agent-activity.jsonl"))
        let bridge = AgentBridge(vault: MemoryAgentVault(AgentVaultState(enabled: true, registrations: [claude])), folder: folder, log: log)
        bridges.append(bridge)
        let presenter = Presenter()
        presenter.answers["Claude Code"] = AgentConsentAnswer(scope: .ownSession, remember: false)
        bridge.presenter = presenter
        bridge.workspace = workspace
        // The fixture's second name stands in for the web: only 127.0.0.1 is local here.
        bridge.localRule = { $0?.host == "127.0.0.1" && ($0?.scheme == "http" || $0?.scheme == "https") }
        bridge.start()
        let agent = try Client(socket: bridge.socketPath(for: claude))
        clients.append(agent)

        func code(_ result: (body: [String: Any], isError: Bool, image: Data?)) -> String? {
            (result.body["error"] as? [String: Any])?["code"] as? String
        }
        func ownerFocusUnchanged(_ moment: String) {
            XCTAssertTrue(NSApp.keyWindow === keyWindow, "key window moved: \(moment)")
            XCTAssertTrue(NSApp.mainWindow === mainWindow, "main window moved: \(moment)")
            XCTAssertEqual(NSApp.isActive, wasActive, "activation changed: \(moment)")
            XCTAssertTrue(window.window?.firstResponder === responder, "first responder moved: \(moment)")
            // The only window that may appear is the 2 pt, 1 % rendering window.
            for other in NSApp.windows where other.isVisible && !visibleWindows.contains(ObjectIdentifier(other)) {
                XCTAssertTrue(AgentStage.shared.isStage(other), "a window appeared: \(moment)")
                XCTAssertLessThanOrEqual(other.frame.width * other.frame.height, 4.01, moment)
                XCTAssertLessThanOrEqual(other.alphaValue, 0.011, moment)
                XCTAssertTrue(other.ignoresMouseEvents, moment)
            }
        }

        let tools = try await agent.reply(try agent.send("tools/list"))
        let names = ((tools["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
        XCTAssertTrue(Set(["open_test_tab", "evaluate", "console", "network", "reset_test_data"]).isSubset(of: names), "\(names)")

        // Load: a test tab, never in a session; the web is refused before a byte goes there.
        let refused = try await agent.call("open_test_tab", ["url": elsewhere])
        XCTAssertEqual(code(refused), "not_local", "\(refused.body)")
        let opened = try await agent.call("open_test_tab", ["url": base + "/app"])
        XCTAssertFalse(opened.isError, "\(opened.body)")
        let page = try XCTUnwrap(opened.body["page"] as? String)
        XCTAssertEqual(opened.body["test"] as? Bool, true)
        XCTAssertEqual(opened.body["status"] as? Int, 200, "\(opened.body)")
        XCTAssertFalse(workspace.catalog.orderedSpaces().contains { space in space.tabs.contains { $0.session.agentTest != nil } },
                       "a test tab is in no session")
        XCTAssertTrue(AgentStage.shared.isLit, "the page renders")

        // A script call carries no gesture: no window opens from it.
        let gesture = try await agent.call("evaluate", ["page": page, "script": "return [navigator.userActivation.isActive, window.open('/app') === null]"])
        XCTAssertEqual(gesture.body["value"] as? [Bool], [false, true], "\(gesture.body)")

        // Act by selector: the click starts a frame loop and a transition, which end only on
        // a page that renders.
        let ready = try await agent.call("wait_for", ["page": page, "selector": "#toggle", "state": "visible"])
        XCTAssertEqual(ready.body["met"] as? Bool, true, "\(ready.body)")
        let ambiguous = try await agent.call("click", ["page": page, "selector": "li"])
        XCTAssertEqual(code(ambiguous), "ambiguous_selector", "\(ambiguous.body)")
        let clicked = try await agent.call("click", ["page": page, "selector": "#toggle"])
        XCTAssertFalse(clicked.isError, "\(clicked.body)")
        let animated = try await agent.call("wait_for", ["page": page, "expression": "document.querySelector('#panel').textContent === 'Panel open'", "timeout": 5])
        XCTAssertEqual(animated.body["met"] as? Bool, true, "\(animated.body)")
        let transitioned = try await agent.call("wait_for", ["page": page, "selector": "#box.done", "state": "attached", "timeout": 5])
        XCTAssertEqual(transitioned.body["met"] as? Bool, true, "\(transitioned.body)")
        let typed = try await agent.call("type", ["page": page, "selector": "#name", "text": "Ada"])
        XCTAssertEqual(typed.body["verified"] as? Bool, true, "\(typed.body)")

        // Assert on the DOM and the app's own state, as an expression or a body, with args.
        let title = try await agent.call("evaluate", ["page": page, "script": "document.title;"])
        XCTAssertEqual(title.body["value"] as? String, "Kit app", "\(title.body)")
        let state = try await agent.call("evaluate", ["page": page, "script": """
            const items = document.querySelectorAll('li').length;
            return { items, clicks: window.appState.clicks, name: document.querySelector('#name').value, sum: a + b };
            """, "args": ["a": 2, "b": 3]])
        let value = try XCTUnwrap(state.body["value"] as? [String: Any], "\(state.body)")
        XCTAssertEqual(value["items"] as? Int, 3)
        XCTAssertEqual(value["clicks"] as? Int, 1)
        XCTAssertEqual(value["name"] as? String, "Ada")
        XCTAssertEqual(value["sum"] as? Int, 5)
        let unsettled = try await agent.call("evaluate", ["page": page, "script": "return {"])
        XCTAssertEqual(code(unsettled), "script_error", "a syntax error is found before the page sees it: \(unsettled.body)")
        let thrown = try await agent.call("evaluate", ["page": page, "script": "throw new TypeError('nope')"])
        XCTAssertEqual(code(thrown), "script_error", "\(thrown.body)")
        let node = try await agent.call("evaluate", ["page": page, "script": "document.body"])
        XCTAssertEqual(code(node), "not_serializable", "\(node.body)")
        let confirmed = try await agent.call("evaluate", ["page": page, "script": "return confirm('Sure?')"])
        XCTAssertEqual(confirmed.body["value"] as? Bool, false, "a dialog raised by a script is cancelled, never held: \(confirmed.body)")

        // Console and network: what the page logged, threw and fetched.
        let idle = try await agent.call("wait_for", ["page": page, "idle": true, "timeout": 10])
        XCTAssertEqual(idle.body["met"] as? Bool, true, "\(idle.body)")
        XCTAssertGreaterThanOrEqual(idle.body["console_errors"] as? Int ?? 0, 3, "\(idle.body)")
        let console = try await agent.call("console", ["page": page, "kinds": ["error", "pageerror", "rejection", "resource_error"]])
        let entries = try XCTUnwrap(console.body["entries"] as? [[String: Any]], "\(console.body)")
        let texts = entries.map { "\($0["kind"] ?? ""): \($0["text"] ?? "")" }
        XCTAssertFalse(texts.contains { $0.contains("Script error") }, "Rain's own scripts leave nothing in the page's console: \(texts)")
        XCTAssertTrue(texts.contains { $0.hasPrefix("error: bad thing happened") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.hasPrefix("rejection:") && $0.contains("rejected on purpose") }, "\(texts)")
        XCTAssertTrue(texts.contains { $0.hasPrefix("resource_error: img") && $0.contains("/missing.png") }, "\(texts)")
        let network = try await agent.call("network", ["page": page])
        let requests = try XCTUnwrap(network.body["entries"] as? [[String: Any]], "\(network.body)")
        XCTAssertTrue(requests.contains { $0["document"] as? Bool == true && $0["trusted"] as? Bool == true && $0["status"] as? Int == 200 }, "\(requests)")
        XCTAssertTrue(requests.contains { ($0["url"] as? String)?.hasSuffix("/api/data") == true && $0["status"] as? Int == 200 }, "\(requests)")
        XCTAssertTrue(requests.contains { ($0["url"] as? String)?.hasSuffix("/api/missing") == true && $0["status"] as? Int == 404 }, "\(requests)")

        // The picture shows the page as it rendered: the box where its transition put it.
        let shot = try await agent.call("screenshot", ["page": page])
        let picture = try XCTUnwrap(shot.image.flatMap(NSBitmapImageRep.init(data:)), "\(shot.body)")
        let scale = Double(picture.pixelsWide) / 1280
        let moved = try XCTUnwrap(picture.colorAt(x: Int(430 * scale), y: Int(230 * scale))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(moved.redComponent, 0.9)
        XCTAssertLessThan(moved.greenComponent, 0.2, "the box moved 400 px")

        // The store is the bench's own: the page's cookie is in it, never in the owner's.
        let bench = try XCTUnwrap(bridge.connections.values.first?.bench)
        let benchCookies = await bench.context.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertTrue(benchCookies.contains { $0.name == "kit_cookie" })
        let ownerCookies = await ProfileDataStores.websiteDataStore(for: personal).httpCookieStore.allCookies()
        XCTAssertFalse(ownerCookies.contains { $0.name == "kit_cookie" }, "the owner's profile store never sees a test cookie")

        // The page can't take the tab to the web: a script, a link or a redirect is cancelled.
        let left = try await agent.call("evaluate", ["page": page, "script": "location.href = '\(elsewhere)'; return 1"])
        XCTAssertFalse(left.isError, "\(left.body)")
        let redirected = try await agent.call("navigate", ["page": page, "url": base + "/away"])
        XCTAssertTrue(((redirected.body["events"] as? [String]) ?? []).contains { $0.hasPrefix("navigation_blocked") }, "\(redirected.body)")
        let direct = try await agent.call("navigate", ["page": page, "url": elsewhere])
        XCTAssertEqual(code(direct), "not_local", "\(direct.body)")
        XCTAssertEqual(server.receivedRequestCount(at: "/elsewhere"), 0, "nothing reached the other address")
        let still = try await agent.call("evaluate", ["page": page, "script": "location.hostname"])
        XCTAssertEqual(still.body["value"] as? String, "127.0.0.1", "\(still.body)")

        // The kit stays in test tabs: never an agent's own tab, never handed over.
        let own = try await agent.call("open_tab", ["url": base + "/api/data"])
        let ownPage = try XCTUnwrap(own.body["page"] as? String, "\(own.body)")
        let ownScript = try await agent.call("evaluate", ["page": ownPage, "script": "1"])
        XCTAssertEqual(code(ownScript), "test_only", "\(ownScript.body)")
        let ownSelector = try await agent.call("click", ["page": ownPage, "selector": "#toggle"])
        XCTAssertEqual(code(ownSelector), "test_only", "\(ownSelector.body)")
        let handed = try await agent.call("hand_over", ["page": page, "reason": "finished"])
        XCTAssertEqual(code(handed), "test_tab", "\(handed.body)")
        let tabs = try await agent.call("list_tabs")
        XCTAssertEqual((tabs.body["tabs"] as? [[String: Any]])?.filter { $0["test"] as? Bool == true }.count, 1, "\(tabs.body)")

        // A link the page opens in a new window becomes another test tab, in the same store.
        let more = try await agent.call("click", ["page": page, "selector": "#more"])
        XCTAssertTrue(((more.body["events"] as? [String]) ?? []).contains("popup_opened"), "\(more.body)")
        let withPopup = try await agent.call("list_tabs")
        let testRows = (withPopup.body["tabs"] as? [[String: Any]])?.filter { $0["test"] as? Bool == true } ?? []
        XCTAssertEqual(testRows.count, 2, "\(withPopup.body)")
        let popup = try XCTUnwrap(testRows.first { $0["page"] as? String != page }?["page"] as? String)
        let popupPath = try await agent.call("wait_for", ["page": popup, "expression": "location.pathname === '/api/data' && document.cookie.includes('kit_cookie')"])
        XCTAssertEqual(popupPath.body["met"] as? Bool, true, "\(popupPath.body)")
        let closedPopup = try await agent.call("close_tab", ["page": popup])
        XCTAssertFalse(closedPopup.isError, "\(closedPopup.body)")

        // A script stuck in a loop costs its tab, never Rain.
        let looping = try await agent.call("evaluate", ["page": page, "script": "while (true) {}", "timeout": 1])
        XCTAssertEqual(code(looping), "script_timeout", "\(looping.body)")
        let gone = try await agent.call("read_page", ["page": page])
        XCTAssertEqual(code(gone), "stale_page", "\(gone.body)")

        // Reset: a fresh store, so the cookie is gone.
        let again = try await agent.call("open_test_tab", ["url": base + "/app"])
        let second = try XCTUnwrap(again.body["page"] as? String, "\(again.body)")
        let reset = try await agent.call("reset_test_data")
        XCTAssertEqual(reset.body["closed"] as? Int, 1, "\(reset.body)")
        let fresh = try await agent.call("open_test_tab", ["url": base + "/api/data"])
        let third = try XCTUnwrap(fresh.body["page"] as? String, "\(fresh.body)")
        let cookie = try await agent.call("evaluate", ["page": third, "script": "document.cookie"])
        XCTAssertEqual(cookie.body["value"] as? String, "", "\(cookie.body)")
        let closedHandle = try await agent.call("console", ["page": second])
        XCTAssertEqual(code(closedHandle), "stale_page", "\(closedHandle.body)")
        ownerFocusUnchanged("while testing")

        // The log has the tool and the host with its port, never the script or the page.
        let lines = (try? String(contentsOf: root.appendingPathComponent("agent-activity.jsonl"), encoding: .utf8)) ?? ""
        XCTAssertTrue(lines.contains("\"evaluate\"") && lines.contains("127.0.0.1:\(server.port)"), lines)
        XCTAssertFalse(lines.contains("appState") || lines.contains("Kit app") || lines.contains("bad thing"), lines)

        // The owner turns the kit off: the test tabs close at once, and the tools refuse.
        bridge.setTestKit(enabled: false)
        XCTAssertTrue(bench.tabs.isEmpty)
        let off = try await agent.call("open_test_tab", ["url": base + "/app"])
        XCTAssertEqual(code(off), "test_kit_off", "\(off.body)")
        bridge.setTestKit(enabled: true)
        let back = try await agent.call("open_test_tab", ["url": base + "/api/data"])
        XCTAssertFalse(back.isError, "\(back.body)")

        // Stop closes the test tabs and their store at once; the rendering window goes dark.
        let liveBench = try XCTUnwrap(bridge.connections.values.first?.bench)
        let thirdView = try XCTUnwrap(liveBench.tabs.first?.session.webView)
        bridge.stopAll()
        XCTAssertTrue(liveBench.tabs.isEmpty)
        XCTAssertNil(thirdView.window, "the page left the rendering window")
        XCTAssertFalse(AgentStage.shared.isLit)
        ownerFocusUnchanged("after Stop")
    }
}
