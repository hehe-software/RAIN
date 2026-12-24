// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import OSLog
import WebKit

/// Shields scripts. Cosmetic transport lives in an isolated world. The page world has no signing API.
@MainActor
enum BrowserScripts {
    /// Marker on every script this type installs, so a rebuild can leave other scripts in place.
    static let shieldMarker = "/* rain-shield-script */"

    /// Cosmetic and stats handlers. Page JavaScript cannot see this world's `window.__rain__`.
    static let passwordsWorld = WKContentWorld.world(name: "rain.passwords")

    private struct Template {
        let source: String
        let parts: [(literal: String, key: String?)]

        init(_ source: String) {
            self.source = source
            var parts: [(String, String?)] = []
            var cursor = source.startIndex
            while let start = source.range(of: "$<", range: cursor..<source.endIndex),
                  let end = source[start.upperBound...].firstIndex(of: ">") {
                parts.append((String(source[cursor..<start.lowerBound]),
                              String(source[start.upperBound..<end])))
                cursor = source.index(after: end)
            }
            parts.append((String(source[cursor...]), nil))
            self.parts = parts
        }

        func render(_ substitutions: [String: String]) -> String {
            var text = ""
            text.reserveCapacity(source.utf8.count)
            for (literal, key) in parts {
                text += literal
                if let key { text += substitutions[key] ?? "$<\(key)>" }
            }
            return text
        }

        func legacy(_ substitutions: [String: String]) -> String {
            var text = source
            var replacements = substitutions
            let payload = replacements.removeValue(forKey: "payload")
            for (key, value) in replacements {
                text = text.replacingOccurrences(of: "$<\(key)>", with: value)
            }
            if let payload {
                text = text.replacingOccurrences(of: "$<payload>", with: payload)
            }
            return text
        }
    }
    private static var templates: [String: Template] = [:]
    // Keep the initial install result and the most recent rebuild. New tabs
    // reuse the initial result even after a document-specific shields rebuild.
    private static var rendered: [String: [(substitutions: [String: String], text: String)]] = [:]

    static func installPasswords(on controller: WKUserContentController, handler: PasswordPageController) {
        controller.add(handler, contentWorld: passwordsWorld, name: "rainPasswords")
        controller.addUserScript(WKUserScript(source: rawSource(named: "login-forms"),
            injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: passwordsWorld))
    }

    static let shieldsWorld = WKContentWorld.world(name: "rain.shields")

    /// Whether a field holds typed text, so the tab isn't put to sleep with it (mac-tab-sleep D6).
    static let formEditsWorld = WKContentWorld.world(name: "rain.formEdits")

    static func installFormEdits(on controller: WKUserContentController, handler: FormEditsHandler) {
        controller.add(handler, contentWorld: formEditsWorld, name: FormEditsHandler.name)
        controller.addUserScript(WKUserScript(source: rawSource(named: "form-edits"),
            injectionTime: .atDocumentStart, forMainFrameOnly: false, in: formEditsWorld))
    }

    /// Verified detection and legacy diagnostic transport.
    static let mediaWorld = WKContentWorld.world(name: "rain.media")
    /// Sidebar state never passes through the page hint relay.
    static let sidebarMediaWorld = WKContentWorld.world(name: "rain.sidebarMedia")

    /// Unique to `mediaSourceStub.js`. Visible tabs must not contain it.
    static let mediaSourceStubMarker = #"strip("ManagedMediaSource")"#

    nonisolated static let launchToken = UUID().uuidString
    /// Lets Rain's page-world scripts register the functions they replace with `nativeMask.js`.
    /// Never shown to a page: unlike `launchToken`, no part of it names a page-visible slot.
    nonisolated static let nativeToken = UUID().uuidString
    /// The `nativeHelper.js` expression with its token filled in.
    static let nativeHelper: String = {
        guard let url = scriptURL(named: "nativeHelper"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            assertionFailure("Missing nativeHelper.js")
            return "function(impl) { return impl; }"
        }
        return text.replacingOccurrences(of: "$<native_token>", with: nativeToken)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac", category: "BrowserScripts")

    static func source(named name: String, replacements: [String: String] = [:]) -> String {
        let text = rawSource(named: name, replacements: replacements)
        guard !text.isEmpty else { return "" }
        return shieldMarker + "\n" + text
    }

    /// Script text with replacements and without the shield marker.
    /// A rebuild drops every script that carries the marker, so a script that must
    /// survive `rebuild` is installed from here.
    static func rawSource(named name: String, replacements: [String: String] = [:]) -> String {
        let template: Template
        if let cached = templates[name] { template = cached }
        else {
            guard let url = scriptURL(named: name),
                  let source = try? String(contentsOf: url, encoding: .utf8) else {
                logger.error("Missing or unreadable user script \(name, privacy: .public).js")
                assertionFailure("Missing or unreadable user script \(name).js")
                return ""
            }
            template = Template(source)
            templates[name] = template
        }
        var substitutions = replacements
        substitutions["token"] = launchToken
        substitutions["native_token"] = nativeToken
        substitutions["native_helper"] = nativeHelper
        // Keep the probe implementation out of bundled JS and Release binaries.
        substitutions["lifecycle_diagnostics"] = ""
        #if DEBUG
        if name == "rain-isolated", TestHostIsolation.isXCTestHost {
            substitutions["lifecycle_diagnostics"] = """
            const pagehideTestMode = true;
            if (pagehideTestMode) {
              document.documentElement.dataset.rainPagehideState = confirmed + ':' + !confirmed;
            }
            """
        }
        #endif
        // Nested placeholders depend on dictionary traversal order. Even equal
        // maps can traverse differently, so neither look up nor store a result.
        let cacheable = !substitutions.values.contains { $0.contains("$<") }
        if cacheable, let cached = rendered[name]?.first(where: { cached in
            cached.substitutions.count == substitutions.count && substitutions.allSatisfy { key, value in
                guard let previous = cached.substitutions[key] else { return false }
                // String equality folds canonically equivalent Unicode. Script
                // payloads must instead preserve the caller's exact UTF-8 bytes.
                return previous.utf8.elementsEqual(value.utf8)
            }
        }) { return cached.text }
        let text = cacheable ? template.render(substitutions) : template.legacy(substitutions)
        #if DEBUG
        // Validate every cache miss using the actual runtime replacement set.
        assert(text.utf8.elementsEqual(template.legacy(substitutions).utf8), "Script template changed bytes: \(name)")
        #endif
        if cacheable {
            if rendered[name, default: []].count == 2 { rendered[name]?.removeLast() }
            rendered[name, default: []].append((substitutions, text))
        }
        return text
    }

    static func install(on controller: WKUserContentController, handlers: BrowserMessageHandlers) {
        addMessageHandlers(on: controller, handlers: handlers)
        addUserScripts(to: controller, cosmeticPayloadJSON: "null")
        assert(
            !controller.userScripts.contains { $0.source.contains(mediaSourceStubMarker) },
            "tab configuration must not include the MediaSource stub"
        )
    }

    /// Tab media scripts plus the MediaSource stub. The stub is not installed on visible tabs.
    /// A rebuild keeps the stub and replaces the shield scripts around it.
    static func installResolver(
        on controller: WKUserContentController,
        handlers: BrowserMessageHandlers,
        cosmeticPayloadJSON: String = "null",
        scriptletSource: String = "",
        mainFrameOrigin: String = ""
    ) {
        addMessageHandlers(on: controller, handlers: handlers)
        addUserScripts(
            to: controller,
            cosmeticPayloadJSON: cosmeticPayloadJSON,
            scriptletSource: scriptletSource,
            mainFrameOrigin: mainFrameOrigin,
            documentID: 1
        )
        controller.addUserScript(
            WKUserScript(
                source: source(named: "mediaSourceStub"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
        )
        assert(
            controller.userScripts.contains { $0.source.contains(mediaSourceStubMarker) },
            "resolver configuration must include the MediaSource stub"
        )
    }

    /// Adds the resolver stub once. Visible tabs do not call this. A later rebuild leaves it in place.
    static func installResolverStub(on controller: WKUserContentController) {
        guard !controller.userScripts.contains(where: { $0.source.contains(mediaSourceStubMarker) }) else { return }
        controller.addUserScript(
            WKUserScript(
                source: source(named: "mediaSourceStub"),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
        )
    }

    static func rebuild(
        on controller: WKUserContentController,
        cosmeticPayloadJSON: String,
        scriptletSource: String,
        mainFrameOrigin: String,
        blockEpoch: UInt,
        documentID: UInt
    ) {
        let preserved = controller.userScripts.filter {
            $0.source.contains(mediaSourceStubMarker) || !$0.source.contains(shieldMarker)
        }
        controller.removeAllUserScripts()
        for script in preserved {
            controller.addUserScript(script)
        }
        addUserScripts(
            to: controller,
            cosmeticPayloadJSON: cosmeticPayloadJSON,
            scriptletSource: scriptletSource,
            mainFrameOrigin: mainFrameOrigin,
            blockEpoch: blockEpoch,
            documentID: documentID
        )
    }

    static func removeHandlers(from controller: WKUserContentController) {
        let names = handlerNames()
        for name in [names.cosmetic, names.classIds, names.stats, names.request, names.document] {
            controller.removeScriptMessageHandler(forName: name, contentWorld: shieldsWorld)
        }
        controller.removeScriptMessageHandler(forName: names.detect, contentWorld: mediaWorld)
        controller.removeScriptMessageHandler(forName: names.media, contentWorld: mediaWorld)
        controller.removeScriptMessageHandler(forName: names.sidebar, contentWorld: sidebarMediaWorld)
    }

    private static func addMessageHandlers(on controller: WKUserContentController, handlers: BrowserMessageHandlers) {
        let names = handlerNames()
        controller.addScriptMessageHandler(handlers.cosmetic, contentWorld: shieldsWorld, name: names.cosmetic)
        controller.addScriptMessageHandler(handlers.classIds, contentWorld: shieldsWorld, name: names.classIds)
        controller.add(handlers.stats, contentWorld: shieldsWorld, name: names.stats)
        controller.addScriptMessageHandler(handlers.request, contentWorld: shieldsWorld, name: names.request)
        controller.addScriptMessageHandler(handlers.document, contentWorld: shieldsWorld, name: names.document)
        controller.add(handlers.detect, contentWorld: mediaWorld, name: names.detect)
        controller.add(handlers.media, contentWorld: mediaWorld, name: names.media)
        controller.addScriptMessageHandler(handlers.sidebar, contentWorld: sidebarMediaWorld, name: names.sidebar)
    }

    private static func addUserScripts(
        to controller: WKUserContentController,
        cosmeticPayloadJSON: String,
        scriptletSource: String = "",
        mainFrameOrigin: String = "",
        blockEpoch: UInt = 0,
        documentID: UInt = 0
    ) {
        let shieldsOn = cosmeticPayloadJSON != "null"
        let replacements = scriptReplacements(
            cosmeticPayloadJSON: cosmeticPayloadJSON,
            blockEpoch: blockEpoch,
            documentID: documentID
        )
        func add(_ name: String, world: WKContentWorld) {
            controller.addUserScript(
                WKUserScript(
                    source: source(named: name, replacements: replacements),
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false,
                    in: world
                )
            )
        }
        // First: the later page-world scripts register their replacements with it.
        add("nativeMask", world: .page)
        add("rain", world: .page)
        if shieldsOn, !scriptletSource.isEmpty {
            controller.addUserScript(
                WKUserScript(
                    source: wrappedScriptletSource(scriptletSource, mainFrameOrigin: mainFrameOrigin),
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: false,
                    in: .page
                )
            )
        }
        add("rain-isolated", world: shieldsWorld)
        add("requestBlocking", world: .page)
        if shieldsOn {
            add("cosmetic", world: shieldsWorld)
        }
        add("farbling", world: .page)
        add("cookieBlock", world: .page)
        add("gpc", world: .page)
        add("mediaBridge", world: .page)
        add("shadowMedia", world: .page)
        add("mediaObserver", world: .page)
        add("mediaDetection", world: .page)
        // Before the agent guard (BrowserRuntime), which locks what this replaces.
        add("pictureInPicture", world: .page)
        add("mediaTransport", world: mediaWorld)
        add("sidebarMedia", world: sidebarMediaWorld)
    }

    /// Runs only when the frame's origin is the main-frame origin. `about:blank` and `srcdoc` walk to the
    /// parent; a sandboxed `srcdoc` frame takes its parent's origin from `location.ancestorOrigins`.
    private static func wrappedScriptletSource(_ scriptletSource: String, mainFrameOrigin: String) -> String {
        let required = jsonString(mainFrameOrigin)
        return shieldMarker + "\n"
            + "(function () {\n"
            + "  var required = " + required + ";\n"
            + "  var origin = \"\";\n"
            + "  try { origin = String(window.location.origin || \"\"); } catch (e) {}\n"
            + "  if (origin === \"null\" || origin === \"\") {\n"
            + "    // about:blank / srcdoc frames inherit the parent's origin\n"
            + "    var w = window;\n"
            + "    try {\n"
            + "      while (w !== w.parent && (origin === \"null\" || origin === \"\")) {\n"
            + "        w = w.parent;\n"
            + "        origin = String(w.location.origin || \"\");\n"
            + "      }\n"
            + "    } catch (e) {\n"
            + "      // A sandboxed srcdoc frame can't read its parent; the frame's own list of\n"
            + "      // ancestors names the page that built it.\n"
            + "      origin = \"\";\n"
            + "      try {\n"
            + "        if (window.location.href === \"about:srcdoc\" && self.origin === \"null\") origin = String(window.location.ancestorOrigins[0] || \"\");\n"
            + "      } catch (e3) {}\n"
            + "    }\n"
            + "  }\n"
            + "  if (origin !== required) return;\n"
            + "  var rainNative = " + nativeHelper + ";\n"
            + "  try {\n"
            + scriptletSource
            + "\n  } catch (e) {\n"
            + "    try { window.__rainScriptletError = String(e && e.message || e); } catch (e2) {}\n"
            + "  }\n"
            + "})();"
    }

    private static func jsonString(_ value: String) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let encoded = String(data: data, encoding: .utf8)
        else {
            return "\"\""
        }
        return encoded
    }

    private static func scriptReplacements(
        cosmeticPayloadJSON: String,
        blockEpoch: UInt,
        documentID: UInt
    ) -> [String: String] {
        let names = handlerNames()
        #if DEBUG
        let debug = "true"
        #else
        let debug = "false"
        #endif
        return [
            "media_handler": names.media,
            "sidebar_handler": names.sidebar,
            "detect_handler": names.detect,
            "cosmetic_handler": names.cosmetic,
            "classids_handler": names.classIds,
            "request_handler": names.request,
            "document_handler": names.document,
            "event_prefix": String(launchToken.prefix(8)),
            "stats_handler": names.stats,
            "shadow_slot": String(launchToken.prefix(8)),
            "media_post_slot": "mp" + String(launchToken.prefix(8)),
            "debug": debug,
            "block_epoch": String(blockEpoch),
            "document_id": String(documentID),
            "payload": cosmeticPayloadJSON,
        ]
    }

    /// Media and detect names are registered in `mediaWorld`, not the page world.
    private static func handlerNames() -> (
        media: String,
        sidebar: String,
        detect: String,
        cosmetic: String,
        classIds: String,
        request: String,
        document: String,
        stats: String
    ) {
        let tokenPrefix = String(launchToken.prefix(8))
        return (
            media: "rainMedia_" + tokenPrefix,
            sidebar: "rainSidebar_" + tokenPrefix,
            detect: "rainDetect_" + tokenPrefix,
            cosmetic: "rainCosmetic_" + tokenPrefix,
            classIds: "rainClassIds_" + tokenPrefix,
            request: "rainRequest_" + tokenPrefix,
            document: "rainDocument_" + tokenPrefix,
            stats: "rainStats_" + tokenPrefix
        )
    }

    private static func scriptURL(named name: String) -> URL? {
        let bundle = Bundle.main
        let subdirectories = ["Browser/Resources/passwords", "Browser/Scripts", "Scripts", "Browser", nil]
        for subdirectory in subdirectories {
            if let url = bundle.url(forResource: name, withExtension: "js", subdirectory: subdirectory) {
                return url
            }
        }
        return bundle.urls(forResourcesWithExtension: "js", subdirectory: nil)?
            .first { $0.deletingPathExtension().lastPathComponent == name }
    }
}
