import AppKit
import XCTest
@testable import MokaAgents
@testable import MokaCore

@MainActor
final class SessionBadgeTests: XCTestCase {
    private let allStatuses: [SessionStatus] = [.starting, .working, .needsApproval, .needsInput, .idle, .doneUnreviewed, .done, .failed]

    private func rgb(_ c: NSColor) -> (Double, Double, Double) {
        let s = c.usingColorSpace(.sRGB)!
        return (Double(s.redComponent) * 255, Double(s.greenComponent) * 255, Double(s.blueComponent) * 255)
    }
    private func assertColour(_ c: NSColor, _ hex: UInt32, file: StaticString = #filePath, line: UInt = #line) {
        let (r, g, b) = rgb(c)
        let want = (Double((hex >> 16) & 255), Double((hex >> 8) & 255), Double(hex & 255))
        XCTAssertEqual(r, want.0, accuracy: 1.01, file: file, line: line)
        XCTAssertEqual(g, want.1, accuracy: 1.01, file: file, line: line)
        XCTAssertEqual(b, want.2, accuracy: 1.01, file: file, line: line)
    }

    func testColourMixes() {
        // Halfway between the two colours, channel by channel.
        assertColour(BadgeColours.mix(ChromeTheme.hex(0xD9874E), toward: ChromeTheme.hex(0x2A1E16)), 0x825232)
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
                let t = chrome.enamel(.tangerine)
                let disc = BadgeColours.disc(t, chrome), paper = BadgeColours.mix(t, toward: chrome.document)
                XCTAssertEqual(rgb(disc).0, rgb(paper).0, accuracy: 1, "the disc washes toward the theme's paper")
                let ink = BadgeColours.mix(t, toward: chrome.text)
                XCTAssertEqual(rgb(BadgeColours.symbol(t, chrome)).2, rgb(ink).2, accuracy: 1, "the glyph toward its ink")
            }
        }
    }

    func testProviderToStripe() {
        XCTAssertEqual(stripe(forProvider: "claude"), .tangerine)
        XCTAssertEqual(stripe(forProvider: "codex"), .meadow)
        XCTAssertEqual(stripe(forProvider: "copilot"), .plum)
        XCTAssertEqual(stripe(forProvider: "gemini"), .lagoon)
        XCTAssertEqual(stripe(forProvider: "something-new"), .lagoon)
        XCTAssertEqual(stripe(forProvider: ""), .lagoon)
    }

    /// Xal was a built-in once; a session it left behind shows like any agent Moka has no mark for.
    func testXalIsAnOrdinaryUnknownProvider() {
        XCTAssertEqual(stripe(forProvider: "xal"), .lagoon)
        RoastTestTheme.with(dark: true, roast: true) {
            let badge = SessionBadgeView(provider: "xal", status: .idle, symbol: "star")
            XCTAssertEqual(badge.glyph?.tiffRepresentation, SessionFormat.symbol("star")?.tiffRepresentation)
            XCTAssertEqual(badge.accessibilityLabel(), "xal, Idle")
        }
    }

    func testStatusDots() {
        let expected: [SessionStatus: (ChromeTheme.Stripe, Bool)?] = [
            .working: (.tangerine, true), .starting: (.tangerine, false),
            .needsApproval: (.marigold, true), .needsInput: (.marigold, true),
            .doneUnreviewed: (.meadow, false), .failed: (.poppy, false),
            .idle: nil, .done: nil]
        XCTAssertEqual(expected.count, allStatuses.count)
        for s in allStatuses {
            let want = expected[s]!
            let got = StatusDot.dot(for: s)
            XCTAssertEqual(got?.stripe, want?.0, "\(s)")
            XCTAssertEqual(got?.glow, want?.1, "\(s)")
        }
    }

    func testWording() {
        let roast: [SessionStatus: String] = [.starting: "Grinding…", .working: "Brewing…", .doneUnreviewed: "Reviewing",
                                              .done: "Served", .idle: "Resting"]
        for s in allStatuses {
            let today = SessionFormat.statusText(s)
            XCTAssertEqual(RoastWording.label(for: s, today: today), roast[s] ?? today, "\(s) roast")
        }
        XCTAssertEqual(RoastWording.label(for: .failed, today: "Failed"), "Failed")
        XCTAssertEqual(RoastWording.label(for: .needsApproval, today: "Needs approval"), "Needs approval")
        XCTAssertEqual(RoastWording.emptyAgents, "Nothing brewing")
    }

    func testUnknownProviderFallsBackToLagoonWithSymbol() {
        RoastTestTheme.with(dark: true, roast: true) {
            let v = SessionBadgeView(provider: "brand-new-agent", status: .working, diameter: 56)
            XCTAssertEqual(v.stripe, .lagoon)
            XCTAssertNotNil(v.glyph)
            XCTAssertEqual(v.glyph?.isTemplate, true)
            XCTAssertEqual(v.accessibilityLabel(), "brand-new-agent, Working")
        }
    }

    func testBadgePixelsUnderRoast() throws {
        let pad = Int(SessionBadgeView.glowPad)
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
                let v = SessionBadgeView(provider: "claude", status: .working, diameter: 56)
                let rep = bitmap(v, dark: dark)
                let px = pixel(rep, x: pad + 14, y: pad + 14)
                let want = BadgeColours.disc(chrome.enamel(.tangerine), chrome)
                XCTAssertEqual(rgb(px).0, rgb(want).0, accuracy: 6)
                XCTAssertEqual(rgb(px).1, rgb(want).1, accuracy: 6)
                let dot = pixel(rep, x: pad + 56 - 6, y: pad + 6)
                XCTAssertEqual(rgb(dot).0, rgb(chrome.enamel(.tangerine)).0, accuracy: 6)
                // The glow (working) reaches past the disc's right and bottom edges instead of being cut flat.
                XCTAssertGreaterThan(pixel(rep, x: pad + 56 + 1, y: pad + 6).alphaComponent, 0.01, "glow right of the ring")
                XCTAssertGreaterThan(pixel(rep, x: pad + 50, y: pad - 1).alphaComponent, 0.01, "glow below the ring")
                // No glow for a status without one: the same points stay clear.
                let still = bitmap(SessionBadgeView(provider: "claude", status: .doneUnreviewed, diameter: 56), dark: dark)
                XCTAssertEqual(pixel(still, x: pad + 56 + 1, y: pad + 6).alphaComponent, 0, accuracy: 0.005)
                XCTAssertEqual(pixel(still, x: pad + 50, y: pad - 1).alphaComponent, 0, accuracy: 0.005)
            }
        }
    }

    func testBadgeKeepsDiameterForLayout() {
        let v = SessionBadgeView(provider: "claude", status: .working, diameter: 28)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        host.addSubview(v)
        NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 10),
                                     v.topAnchor.constraint(equalTo: host.topAnchor, constant: 10)])
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(v.alignmentRect(forFrame: v.frame).size, NSSize(width: 28, height: 28))
        XCTAssertEqual(v.alignmentRect(forFrame: v.frame).origin.x, 10, accuracy: 0.01)
    }

    /// Under a non-roast theme the badge is today's `ProviderBadge`, pixel for pixel, for every profile and symbol.
    func testNonRoastMatchesTodaysProviderBadge() throws {
        let pad = Int(SessionBadgeView.glowPad)
        let cases: [(String, String, SessionStatus)] = [
            ("claude", "sparkles", .working), ("codex", "sparkles", .done), ("copilot", "sparkles", .idle),
            ("custom-agent", "star", .failed), ("gemini", "bolt", .done)]
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: false) {
                for (id, symbol, status) in cases {
                    let badge = SessionBadgeView(provider: id, status: status, diameter: 56, symbol: symbol)
                    XCTAssertNil(badge.roastStyleInEffect)
                    let today = ProviderBadge(size: 56)
                    today.profileID = id; today.symbol = symbol; today.muted = status == .done
                    let a = bitmap(badge, dark: dark), b = bitmap(today, dark: dark)
                    var worst = 0.0
                    for y in 0..<56 { for x in 0..<56 {
                        let p = pixel(a, x: pad + x, y: pad + y), q = pixel(b, x: x, y: y)
                        worst = max(worst, abs(p.redComponent - q.redComponent), abs(p.greenComponent - q.greenComponent),
                                    abs(p.blueComponent - q.blueComponent), abs(p.alphaComponent - q.alphaComponent))
                    } }
                    XCTAssertLessThanOrEqual(worst, 1.0 / 255, "\(id)/\(symbol)/\(status) dark=\(dark)")
                    XCTAssertNil(badge.layer?.sublayers?.first, "no extra layers")
                }
            }
        }
    }

    func testSnapshotsOfEveryProviderAndStatus() {
        let providers = ["claude", "codex", "copilot", "gemini"]
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let grid = NSView()
                let cell: CGFloat = 44
                let rows = providers.count + 1
                let chrome = ThemeRegistry.shared.resolvedChrome(dark: dark)
                grid.wantsLayer = true
                grid.layer?.backgroundColor = chrome.panel.cgColor
                for (r, p) in providers.enumerated() {
                    for (c, s) in allStatuses.enumerated() {
                        let v = SessionBadgeView(provider: p, status: s, diameter: 32)
                        let pad = SessionBadgeView.glowPad
                        v.frame = NSRect(x: 8 + CGFloat(c) * cell - pad, y: 8 + CGFloat(rows - 1 - r) * cell - pad, width: 32 + 2 * pad, height: 32 + 2 * pad)
                        grid.addSubview(v)
                    }
                }
                // Non-roast row for comparison: drawn by forcing the today path.
                for (c, s) in allStatuses.enumerated() {
                    let v = ProviderBadge(size: 32)
                    v.profileID = "claude"; v.muted = s == .done
                    v.frame = NSRect(x: 8 + CGFloat(c) * cell, y: 8, width: 32, height: 32)
                    grid.addSubview(v)
                }
                let size = NSSize(width: 16 + CGFloat(allStatuses.count) * cell, height: 16 + CGFloat(rows) * cell)
                ViewSnapshot.write(grid, size: size, dark: dark, name: "badges-\(dark ? "dark" : "light")-roast")
                XCTAssertFalse(ViewSnapshot.png(grid, size: size, dark: dark).isEmpty)
            }
        }
    }

    /// Records the contrast of the three text colours over the darkest and lightest sidebar backdrop pixels
    /// (x 40-340 of a 1280x800 window, no glass). Only `text` is asserted; secondary/muted are recorded because the
    /// owner accepted about 4:1 and 3:1 there, which is why essential sidebar text must never use `mutedText`.
    func testSidebarTextContrastOnBackdrop() throws {
        for theme in [BuiltInThemes.darkRoast, BuiltInThemes.lightRoast] {
            let backdrop = try XCTUnwrap(RoastStyle.for(theme)).backdrop
            let img = PaintedBackdropView(backdrop: backdrop).renderedImage(for: CGSize(width: 1280, height: 800), scale: 1)
            let (w, h) = (img.width, img.height)
            var data = [UInt8](repeating: 0, count: w * h * 4)
            data.withUnsafeMutableBytes { buf in
                let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            var darkest = NSColor.white, lightest = NSColor.black
            var lo = 2.0, hi = -1.0
            for y in stride(from: 0, to: h, by: 2) {
                for x in 40...340 {
                    let i = (y * w + x) * 4
                    let c = NSColor(srgbRed: CGFloat(data[i]) / 255, green: CGFloat(data[i + 1]) / 255, blue: CGFloat(data[i + 2]) / 255, alpha: 1)
                    let l = Contrast.luminance(c)
                    if l < lo { lo = l; darkest = c }
                    if l > hi { hi = l; lightest = c }
                }
            }
            let chrome = ChromeTheme(theme: theme)
            for (name, surface) in [("darkest", darkest), ("lightest", lightest)] {
                for (n, col) in [("text", chrome.text), ("secondaryText", chrome.secondaryText), ("mutedText", chrome.mutedText)] {
                    let r = Contrast.ratio(col, surface)
                    let line = "\(theme.id) \(name) \(n) \(String(format: "%.2f", r))"
                    XCTContext.runActivity(named: "contrast \(line)") { _ in }
                    if n == "text" { XCTAssertGreaterThanOrEqual(r, 4.5, "\(line)") }
                }
            }
        }
    }

    // MARK: helpers

    private func bitmap(_ v: NSView, dark: Bool) -> NSBitmapImageRep {
        v.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        v.frame = NSRect(x: 0, y: 0, width: v.frame.width, height: v.frame.height)
        let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep
    }
    /// Pixel at (x, y) in points measured from the bottom-left of the view (the bitmap may be 1x or 2x).
    private func pixel(_ rep: NSBitmapImageRep, x: Int, y: Int) -> NSColor {
        let k = rep.size.width > 0 ? CGFloat(rep.pixelsWide) / rep.size.width : 1
        let fromTop = rep.pixelsHigh - 1 - Int(CGFloat(y) * k)
        return rep.colorAt(x: Int(CGFloat(x) * k), y: fromTop)!.usingColorSpace(.sRGB)!
    }
}
