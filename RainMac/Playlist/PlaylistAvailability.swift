// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

/// Add controls follow the enabled flag. Existing items stay in the library
/// when that flag is off. Preparation is a separate gate and is not in this slice.
enum PlaylistAvailability {
    static var isEnabled: Bool { RainConfiguration.playlistFlags().enabled }
}
