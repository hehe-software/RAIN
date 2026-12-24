// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AppKit
import os
import QuartzCore
import WebKit
import XCTest
@testable import RainMac

/// A measuring tour, not a gate: it drives each chrome transition in a real
/// window over a heavy page and prints how many display frames the main thread
/// missed. Opt in with `TEST_RUNNER_RAIN_MOTION_TOUR=1`.
@MainActor
final class MotionTourTests: XCTestCase {
    private var workspaces: [BrowserWorkspace] = []

    override func tearDown() async throws {
        var closing = workspaces
        workspaces.removeAll()
        await UIReviewSnapshots.release(&closing)
    }

    func testMotionTour() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_MOTION_TOUR"] == "1",
                          "Set TEST_RUNNER_RAIN_MOTION_TOUR=1 to measure")
        Motion.playsInTestHost = true
        // Measure the app's motion, not this Mac's Reduce Motion: Full unless asked for Reduced.
        let settings = BrowserAppearanceSettings.shared
        let previousMotion = settings.motion
        settings.motion = ProcessInfo.processInfo.environment["RAIN_MOTION_MODE"] == "reduced" ? .reduced : .full
        defer {
            Motion.playsInTestHost = false
            settings.motion = previousMotion
        }
        let server = try PlaylistFixtureServer()
        defer { server.stop() }
        server.setRoutes(["/heavy": Self.heavyPage(title: "Heavy A"), "/other": Self.heavyPage(title: "Heavy B")],
                         cacheable: false)
        let heavy = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/heavy"))
        let other = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/other"))
        let workspace = makeWorkspace()
        let controller = try workspace.newWindow()
        let window = try XCTUnwrap(controller.window)
        let screen = try XCTUnwrap(NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
        let visible = screen.visibleFrame
        window.setFrame(NSRect(x: visible.minX + 40, y: visible.minY + 40,
                               width: min(1280, visible.width - 80), height: min(820, visible.height - 80)), display: true)
        WindowOrdering.makeKeyAndOrderFront(window)
        try await load(heavy, title: "Heavy A", in: controller)
        let firstID = controller.session.id
        _ = try workspace.newTab(from: controller)
        try await load(other, title: "Heavy B", in: controller)
        let secondID = controller.session.id
        controller.toolbarAddress.endEditing()
        await UIReviewSnapshots.pump(10)

        let meter = FrameMeter()
        let root = try XCTUnwrap(window.contentView)
        meter.start(on: root)
        defer { meter.stop() }
        // Time for a profiler to attach to the host.
        if let pause = Double(ProcessInfo.processInfo.environment["RAIN_MOTION_PAUSE"] ?? "") { try await settle(pause) }
        try await settle(0.6)
        var rows: [String] = []
        let filming = ProcessInfo.processInfo.environment["RAIN_MOTION_FILM"] == "1"
        let signposter = OSSignposter(subsystem: "\(Bundle.main.bundleIdentifier ?? "hehe.software.rain.mac").tests", category: "MotionTour")
        func measure(_ name: String, seconds: Double = 0.6, sample: (() -> CGFloat)? = nil,
                     _ action: () throws -> Void) async throws {
            try await settle(0.35)
            meter.sample = sample
            let signpost = signposter.beginInterval("motion", id: signposter.makeSignpostID(), "\(name, privacy: .public)")
            let start = CACurrentMediaTime()
            try action()
            let blocked = CACurrentMediaTime() - start
            if filming {
                // Renders the on-screen (presentation) layer tree at fixed offsets. Web
                // content is drawn out of process and shows blank; chrome is exact.
                var frames: [CGImage] = []
                for offset in Self.filmOffsets {
                    while CACurrentMediaTime() - start < offset { try await Task.sleep(for: .milliseconds(1)) }
                    if let image = Filmstrip.frame(of: root) { frames.append(image) }
                }
                if let url = Filmstrip.write(frames, name: name) { print("FILM \(name) \(url.path)") }
                try await settle(max(0, seconds - (CACurrentMediaTime() - start)))
            } else {
                try await settle(seconds)
            }
            signposter.endInterval("motion", signpost)
            rows.append(meter.row(name, from: start, to: start + seconds, blockedMs: blocked * 1000))
            meter.sample = nil
        }
        let field = controller.toolbarAddress
        // The capsule grows through a mask (filmstrips can't render masks): sample it on screen.
        let fieldWidth: () -> CGFloat = {
            func masked(_ view: NSView) -> CALayer? {
                if let mask = view.layer?.mask { return mask }
                for child in view.subviews { if let found = masked(child) { return found } }
                return nil
            }
            guard let mask = masked(field) else { return field.frame.width }
            return (mask.presentation() ?? mask).bounds.width
        }

        // The web area's drawn leading edge: its model frame plus the fold's translation.
        let pageWidth: () -> CGFloat = {
            let fold = controller.foldHost.pageFold
            let model = fold.convert(fold.bounds, to: nil).minX
            guard let layer = fold.layer else { return model }
            return model + Motion.current(layer, "transform.translation.x")
        }
        try await measure("sidebar hide", sample: pageWidth) { controller.toggleSidebar(nil) }
        try await measure("sidebar show", sample: pageWidth) { controller.toggleSidebar(nil) }
        let pageHeight: () -> CGFloat = { controller.session.webView?.frame.height ?? 0 }
        try await measure("find open", sample: pageHeight) { controller.presentFind() }
        try await measure("find close", sample: pageHeight) { controller.hideFindBanner(nil) }
        try await measure("overview open", seconds: 0.8) { controller.showTabs(nil) }
        try await measure("overview close", seconds: 0.8) { controller.showTabs(nil) }
        try await measure("address edit", sample: fieldWidth) { controller.focusAddress() }
        try await measure("address end", sample: fieldWidth) { controller.toolbarAddress.endEditing() }
        // The text rides the capsule's leading edge on an ordinary layer: its slide is traceable.
        let textSlide: () -> CGFloat = {
            guard let layer = field.field.layer else { return 0 }
            return ((layer.presentation() ?? layer).value(forKeyPath: "transform.translation.x") as? CGFloat) ?? 0
        }
        try await measure("address edit text", sample: textSlide) { controller.focusAddress() }
        try await measure("address end text", sample: textSlide) { controller.toolbarAddress.endEditing() }
        try await measure("tab switch") { try workspace.selectTab(firstID) }
        try await measure("tab switch back") { try workspace.selectTab(secondID) }
        try await measure("new tab") { _ = try workspace.newTab(from: controller) }
        try await measure("close tab") { try workspace.perform(.close, on: controller.session.id, in: controller) }

        let header = String(format: "%-18@ %6@ %6@ %7@ %8@ %9@ %6@", "motion" as NSString, "frames" as NSString,
                            "ideal" as NSString, "missed" as NSString, "worst ms" as NSString, "action ms" as NSString,
                            "steps" as NSString)
        print("MOTION TOUR @ \(Int(meter.rate)) Hz, motion \(settings.motion.rawValue)\n\(header)\n" + rows.joined(separator: "\n"))
    }

    /// What a fold looks like frame by frame, on screen: where each New Tab field (centred
    /// content), the card and the sidebar are drawn at every display frame of a Hide and a
    /// Show, with the sidebar on either side and with a split in the card. Opt in with
    /// `TEST_RUNNER_RAIN_MOTION_FOLD=1`; prints a trace and a summary per fold.
    func testSidebarFoldTrace() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["RAIN_MOTION_FOLD"] == "1",
                          "Set TEST_RUNNER_RAIN_MOTION_FOLD=1 to trace")
        Motion.playsInTestHost = true
        let settings = BrowserAppearanceSettings.shared
        let previousMotion = settings.motion
        let previousStyle = settings.newTabStyle
        let previousSide = settings.sidebarSide
        settings.motion = .full
        defer {
            Motion.playsInTestHost = false
            settings.motion = previousMotion
            settings.newTabStyle = previousStyle
            settings.sidebarSide = previousSide
        }
        let cases: [(style: BrowserAppearanceSettings.NewTabStyle, side: BrowserAppearanceSettings.SidebarSide, split: Bool)] = [
            (.addressField, .leading, false), (.startPage, .leading, false),
            (.addressField, .trailing, false), (.addressField, .leading, true), (.addressField, .trailing, true),
        ]
        // `TEST_RUNNER_RAIN_MOTION_HZ=60` traces on a display of that rate (default: the fastest).
        let hertz = ProcessInfo.processInfo.environment["RAIN_MOTION_HZ"].flatMap(Int.init)
        for item in cases {
            settings.newTabStyle = item.style
            settings.sidebarSide = item.side
            let workspace = makeWorkspace()
            let controller = try workspace.newWindow()
            let window = try XCTUnwrap(controller.window)
            let screen = try XCTUnwrap(hertz.flatMap { rate in NSScreen.screens.first { $0.maximumFramesPerSecond == rate } }
                ?? NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond })
            let visible = screen.visibleFrame
            window.setFrame(NSRect(x: visible.minX + 40, y: visible.minY + 40,
                                   width: min(1280, visible.width - 80), height: min(820, visible.height - 80)), display: true)
            WindowOrdering.makeKeyAndOrderFront(window)
            if item.split {
                let first = controller.session.id
                _ = try workspace.newTab(from: controller)
                try workspace.selectTab(first)
                controller.splitSideBySide(nil)
            }
            await UIReviewSnapshots.pump(10)
            try await settle(0.8)
            let root = try XCTUnwrap(window.contentView)
            let sampler = FoldSampler(root: root, overlay: controller.foldHost.overlay,
                                      card: controller.foldHost.pageFold, trailing: item.side == .trailing)
            sampler.start()
            defer { sampler.stop() }
            try await settle(0.3)
            let label = "\(item.style.rawValue) \(item.side.rawValue)\(item.split ? " split" : "")"
            for name in ["hide", "show"] {
                sampler.begin()
                controller.toggleSidebar(nil)
                try await settle(0.7)
                print(sampler.report("\(label) \(name)"))
                try await settle(0.3)
            }
            window.close()
            await UIReviewSnapshots.pump(5)
        }
    }

    private static let filmOffsets: [Double] = [0, 0.03, 0.06, 0.10, 0.15, 0.22, 0.32, 0.5]

    private func settle(_ seconds: Double) async throws {
        let end = CACurrentMediaTime() + seconds
        while CACurrentMediaTime() < end { try await Task.sleep(for: .milliseconds(4)) }
    }

    private func makeWorkspace() -> BrowserWorkspace {
        let workspace = BrowserWorkspace(mode: .normal, sessionFactory: { id, url in
            BrowserSession(id: id, committedURL: url, browsingContext: BrowsingContext(mode: .normal),
                           rulesLoader: { _ in [] }, webViewFactory: { configuration in
                configuration.websiteDataStore = .nonPersistent()
                return WKWebView(frame: .zero, configuration: configuration)
            })
        }, sidebarWidths: SidebarWidthStore(defaults: TestHostIsolation.defaults))
        workspaces.append(workspace)
        return workspace
    }

    private func load(_ url: URL, title: String, in controller: BrowserWindowController) async throws {
        controller.session.addressText = url.absoluteString
        controller.session.submitAddress()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !(controller.session.webView?.isLoading == false && controller.session.title == title),
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(controller.session.title, title)
        await UIReviewSnapshots.pump(5)
    }

    /// A long, reflow-sensitive article: width changes re-wrap every paragraph.
    private static func heavyPage(title: String) -> String {
        // RAIN_MOTION_PAGE=light separates chrome cost from page reflow cost.
        if ProcessInfo.processInfo.environment["RAIN_MOTION_PAGE"] == "light" {
            return "<html><head><title>\(title)</title><meta name=\"theme-color\" content=\"#2d5b8a\"></head><body>Light page</body></html>"
        }
        let paragraph = String(repeating: "Rain measures how chrome motion feels over a page that reflows. ", count: 12)
        let cards = (0..<120).map { "<div class='c'><h3>Card \($0)</h3><p>\(paragraph)</p></div>" }.joined()
        return """
        <html><head><title>\(title)</title><meta name="theme-color" content="#2d5b8a">
        <style>body{font:15px -apple-system;margin:0;display:grid;grid-template-columns:repeat(auto-fill,minmax(260px,1fr));gap:12px;padding:12px}
        .c{border-radius:12px;padding:12px;background:linear-gradient(#fff,#eef);box-shadow:0 2px 8px #0003}</style></head>
        <body>\(cards)</body></html>
        """
    }
}

/// Records every display-link callback. A gap longer than 1.5 frames means the
/// main thread missed that frame's commit.
@MainActor
final class FrameMeter: NSObject {
    private var link: CADisplayLink?
    private var stamps: [CFTimeInterval] = []
    private var samples: [(CFTimeInterval, CGFloat)] = []
    /// Read once per frame; distinct values show how often an animated property actually changed.
    var sample: (() -> CGFloat)?
    private(set) var frame: CFTimeInterval = 1.0 / 60
    var rate: Double { 1 / frame }

    func start(on view: NSView) {
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        stamps.append(now)
        if let sample { samples.append((now, sample())) }
        if link.duration > 0 { frame = link.duration }
    }

    func row(_ name: String, from start: CFTimeInterval, to end: CFTimeInterval, blockedMs: Double) -> String {
        var times = stamps.filter { $0 >= start && $0 <= end }
        times.insert(start, at: 0)
        times.append(end)
        var worst = 0.0
        var missed = 0
        for (a, b) in zip(times, times.dropFirst()) {
            let gap = b - a
            worst = max(worst, gap)
            if gap > frame * 1.5 { missed += Int((gap / frame).rounded()) - 1 }
        }
        let ideal = Int(((end - start) / frame).rounded())
        let window = samples.filter { $0.0 >= start && $0.0 <= end }
        let values = window.map(\.1)
        if ProcessInfo.processInfo.environment["RAIN_MOTION_TRACE"] == "1", !window.isEmpty {
            print("TRACE \(name): " + window.map { String(format: "%.0f@%.0f", $0.1, ($0.0 - start) * 1000) }.joined(separator: " "))
        }
        let steps = zip(values, values.dropFirst()).filter { abs($0 - $1) > 0.01 }.count
        samples.removeAll()
        return String(format: "%-18@ %6d %6d %7d %8.1f %9.1f %6@", name as NSString, times.count - 2, ideal,
                      missed, worst * 1000, blockedMs, (values.isEmpty ? "-" : "\(steps)") as NSString)
    }
}

/// Captures what the compositor would show: the presentation layer tree.
@MainActor
enum Filmstrip {
    static func frame(of view: NSView, scale: CGFloat = 0.5) -> CGImage? {
        guard let layer = view.layer, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = Int(view.bounds.width * scale), height = Int(view.bounds.height * scale)
        guard width > 0, height > 0, let context = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        if layer.isGeometryFlipped || view.isFlipped {
            context.translateBy(x: 0, y: view.bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        (layer.presentation() ?? layer).render(in: context)
        return context.makeImage()
    }

    /// Stacks the frames vertically into one PNG in the host's temporary folder.
    static func write(_ frames: [CGImage], name: String) -> URL? {
        guard let first = frames.first, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let gap = 6
        let height = frames.reduce(0) { $0 + $1.height + gap }
        guard let context = CGContext(data: nil, width: first.width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: first.width, height: height))
        var y = height
        for frame in frames {
            y -= frame.height
            context.draw(frame, in: CGRect(x: 0, y: y, width: frame.width, height: frame.height))
            y -= gap
        }
        guard let image = context.makeImage() else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("film-\(name.replacingOccurrences(of: " ", with: "-")).png")
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
        try? data.write(to: url)
        return url
    }
}

/// Samples, at every display frame, where the fold's parts are drawn (presentation tree,
/// window x): every visible editable text field in the card wider than 40 pt (each pane's
/// New Tab field: its centre is what centred content does), the card's edges and the
/// sidebar's edges.
@MainActor
final class FoldSampler: NSObject {
    struct Row { let t: Double; let fields: [CGFloat]; let cardMin: CGFloat; let cardMax: CGFloat; let side: CGRect? }
    private let root: NSView
    private let overlay: NSView
    private let card: NSView
    private let trailing: Bool
    private var link: CADisplayLink?
    private var rows: [Row] = []
    private var began: CFTimeInterval = 0

    init(root: NSView, overlay: NSView, card: NSView, trailing: Bool = false) {
        self.root = root
        self.overlay = overlay
        self.card = card
        self.trailing = trailing
    }

    func start() {
        let link = root.displayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() { link?.invalidate(); link = nil }

    func begin() {
        rows.removeAll()
        began = CACurrentMediaTime()
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard began > 0 else { return }
        let fields = Self.fields(in: card).compactMap { drawn($0)?.midX }.sorted()
        let cardRect = drawn(card) ?? .zero
        let side = overlay.isHidden ? nil : drawn(overlay)
        rows.append(Row(t: (CACurrentMediaTime() - began) * 1000, fields: fields,
                        cardMin: cardRect.minX, cardMax: cardRect.maxX, side: side))
    }

    /// A view's drawn frame in the root layer's space, transforms and running animations included.
    private func drawn(_ view: NSView) -> CGRect? {
        guard let layer = view.layer, let rootLayer = root.layer else { return nil }
        let shown = layer.presentation() ?? layer
        let base = rootLayer.presentation() ?? rootLayer
        return shown.convert(shown.bounds, to: base)
    }

    private static func fields(in view: NSView) -> [NSView] {
        var found: [NSView] = []
        func walk(_ v: NSView) {
            if let text = v as? NSTextField, text.isEditable, !text.isHiddenOrHasHiddenAncestor,
               text.bounds.width > 40 { found.append(text) }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    func report(_ name: String) -> String {
        func fmt(_ v: CGFloat?) -> String { v.map { String(format: "%.1f", $0) } ?? "-" }
        var lines = ["FOLD \(name): \(rows.count) frames  t ms | fields mid | card min..max | sidebar min..max"]
        for row in rows {
            lines.append(String(format: "  %6.1f | %@ | %@..%@ | %@..%@", row.t, row.fields.map(fmt).joined(separator: " ") as NSString,
                                fmt(row.cardMin), fmt(row.cardMax), fmt(row.side?.minX), fmt(row.side?.maxX)))
        }
        let counts = Set(rows.map(\.fields.count))
        if counts.count == 1, let count = counts.first, count > 0 {
            for index in 0..<count {
                let path = rows.map { $0.fields[index] }
                guard let first = path.first, let last = path.last, path.count > 2 else { continue }
                let direction: CGFloat = last >= first ? 1 : -1
                let steps = zip(path, path.dropFirst()).map { ($1 - $0) * direction }
                let backward = steps.filter { $0 < -0.5 }
                let lo = min(first, last), hi = max(first, last)
                let overshoot = path.map { max(lo - $0, $0 - hi, 0) }.max() ?? 0
                lines.append(String(format: "  SUMMARY field %d %.1f → %.1f (travel %.1f): largest step %.1f, backward steps %d (worst %.1f), overshoot %.1f",
                                    index + 1, first, last, abs(last - first), steps.map(abs).max() ?? 0, backward.count,
                                    backward.min().map(abs) ?? 0, overshoot))
            }
        } else {
            lines.append("  SUMMARY fields per frame vary: \(counts.sorted())")
        }
        // The sidebar's first sampled frame can still show its pre-fold presentation, so the
        // gap skips it.
        let gaps = rows.dropFirst().compactMap { row -> CGFloat? in
            guard let side = row.side else { return nil }
            return trailing ? side.minX - row.cardMax : row.cardMin - side.maxX
        }
        if let lo = gaps.min(), let hi = gaps.max() {
            lines.append(String(format: "  SUMMARY gap between sidebar and card %.1f … %.1f", lo, hi))
        }
        return lines.joined(separator: "\n")
    }
}
