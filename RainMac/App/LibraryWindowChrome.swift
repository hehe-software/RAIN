// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import SwiftUI

@MainActor
enum LibraryMotion {
    static func rows() -> Animation? {
        #if DEBUG
        if TestHostIsolation.isXCTestHost && !Motion.playsInTestHost { return nil }
        #endif
        return Motion.reduceMotion ? .easeOut(duration: Motion.reduced) : Motion.chrome.animation
    }
}

struct LibraryEmptyState: View {
    let title: String
    let symbol: String
    let message: String

    var body: some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(message))
    }
}
