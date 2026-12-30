// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import XCTest
@testable import RainMac

/// mac-app-icons: a chosen icon reaches the running app in Rain's light and dark look, survives
/// a relaunch, and the standard one hands the icon back to the bundle.
@MainActor
final class AppIconFlowTests: XCTestCase {
    func testChosenIconFollowsTheLookAndReturnsToTheBundle() throws {
        for icon in AppIconChoice.all {
            for dark in [false, true] {
                XCTAssertEqual(icon.image(dark: dark, pixels: 512)?.width, 512, "\(icon.id) dark: \(dark)")
            }
        }

        let suite = "AppIconFlowTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let savedAppearance = NSApp.appearance
        defer {
            NSApp.appearance = savedAppearance
            NSApp.applicationIconImage = nil
            defaults.removePersistentDomain(forName: suite)
        }
        NSApp.appearance = NSAppearance(named: .aqua)
        let bundled = try corner()
        let settings = AppIconSettings(defaults: defaults)
        settings.start()
        XCTAssertEqual(try corner(), bundled)

        // Comic: yellow ground in light, violet in dark.
        settings.select(try XCTUnwrap(AppIconChoice.all.first { $0.id == "comic" }))
        let light = try corner()
        XCTAssertGreaterThan(light[0], light[2])
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let dark = try corner()
        XCTAssertGreaterThan(dark[2], dark[0])

        // A relaunch reads the choice; an icon that is gone falls back to the standard one.
        XCTAssertEqual(AppIconSettings(defaults: defaults).choice.id, "comic")
        settings.select(.standard)
        XCTAssertEqual(try corner(), bundled)
        defaults.set("gone", forKey: AppIconSettings.key)
        XCTAssertEqual(AppIconSettings(defaults: defaults).choice, .standard)
    }

    /// RGB of the app icon near its lower left, inside the shape and clear of the drawings.
    private func corner() throws -> [UInt8] {
        let image = try XCTUnwrap(NSApp.applicationIconImage)
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64, bitsPerSample: 8,
                                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
        let data = try XCTUnwrap(rep.bitmapData)
        let offset = 44 * rep.bytesPerRow + 11 * 4
        return (0..<3).map { data[offset + $0] }
    }
}
