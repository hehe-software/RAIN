// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import WebKit

/// Receives `form-edits.js`'s reports for one tab: whether a frame holds text the person
/// typed (mac-tab-sleep D6). Only messages from its own content world count.
@MainActor
final class FormEditsHandler: NSObject, WKScriptMessageHandler {
    static let name = "rainFormEdits"
    private weak var session: BrowserSession?

    init(session: BrowserSession) {
        self.session = session
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.world == BrowserScripts.formEditsWorld,
              let body = message.body as? [String: Any],
              let key = body["key"] as? String, (1...16).contains(key.count),
              let typed = body["typed"] as? Bool else { return }
        session?.noteTypedText(key: key, typed: typed)
    }
}
