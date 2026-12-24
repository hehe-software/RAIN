// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

let info = ProcessInfo.processInfo
let thermal: String
switch info.thermalState {
case .nominal: thermal = "nominal"
case .fair: thermal = "fair"
case .serious: thermal = "serious"
case .critical: thermal = "critical"
@unknown default: thermal = "unknown"
}

let payload: [String: Any] = [
    "thermalState": thermal,
    "isLowPowerModeEnabled": info.isLowPowerModeEnabled,
    "note": "system thermalState, not degrees C and not process-specific",
]
let data = try JSONSerialization.data(withJSONObject: payload, options: [])
if let line = String(data: data, encoding: .utf8) {
    FileHandle.standardOutput.write(Data((line + "\n").utf8))
}
