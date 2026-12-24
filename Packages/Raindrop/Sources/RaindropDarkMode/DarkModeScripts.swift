// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import WebKit

@MainActor
public enum DarkModeScripts {
    static let resourceBundle = Bundle.module
    public static let engineMarker = "/* rain-dark-engine */"
    public static let configMarker = "/* rain-dark-config */"
    public static let contentWorld = WKContentWorld.world(name: "rain.dark")

    public static func handlerName(launchToken: String) -> String {
        "rainDark_" + String(launchToken.prefix(8))
    }

    public static let engineSource: String = {
        let names = ["color", "theme", "modify", "variables", "image", "inline", "css", "shadow", "manager", "fixes"]
        var parts = [engineMarker]
        for name in names + ["rain-dark"] {
            let directory: String? = name == "rain-dark" ? nil : "engine"
            guard let url = Bundle.module.url(forResource: name, withExtension: "js", subdirectory: directory),
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                assertionFailure("Missing bundled dark mode resource"); return ""
            }
            parts.append(text)
        }
        return parts.joined(separator: "\n;\n")
    }()

    public static func configSource(_ config: DarkModeConfig, shieldMarker: String) -> String {
        let json = (try? JSONSerialization.data(withJSONObject: config.json)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return shieldMarker + configMarker + "\nwindow.__rainDark && window.__rainDark.start(\(json));"
    }

    public static func installDark(on controller: WKUserContentController, handler: any WKScriptMessageHandlerWithReply,
                                   handlerName: String) {
        controller.addScriptMessageHandler(handler, contentWorld: contentWorld, name: handlerName)
        let existing = controller.userScripts.map { $0 }
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: engineSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: contentWorld))
        for script in existing { controller.addUserScript(script) }
    }

    public static func replaceDarkConfig(on controller: WKUserContentController, source: String) {
        let kept = controller.userScripts.filter { !$0.source.contains(configMarker) }
        controller.removeAllUserScripts()
        for script in kept { controller.addUserScript(script) }
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: contentWorld))
    }

    public static func removeDark(on controller: WKUserContentController, handlerName: String) {
        controller.removeScriptMessageHandler(forName: handlerName, contentWorld: contentWorld)
        let kept = controller.userScripts.filter { !$0.source.contains(engineMarker) && !$0.source.contains(configMarker) }
        controller.removeAllUserScripts()
        for script in kept { controller.addUserScript(script) }
    }
}
