import XCTest
import AppKit
@testable import IDEmCore

@MainActor
final class PaintedBackdropTests: XCTestCase {
    private var dark: RoastBackdrop { RoastStyle.for(BuiltInThemes.darkRoast)!.backdrop }
    private var light: RoastBackdrop { RoastStyle.for(BuiltInThemes.lightRoast)!.backdrop }

    /// HSB saturation of the pixel at (x, y) measured from the top-left of the image.
    private func saturation(_ img: CGImage, x: Int, y: Int) -> CGFloat {
        var px = [UInt8](repeating: 0, count: 4)
        px.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
        }
        let c = NSColor(srgbRed: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        return c.saturationComponent
    }

    func testRendersAndCachesPerSize() {
        let v = PaintedBackdropView(backdrop: dark)
        let a = v.renderedImage(for: CGSize(width: 1280, height: 800), scale: 1)
        XCTAssertTrue(a === v.renderedImage(for: CGSize(width: 1280, height: 800), scale: 1))
        XCTAssertFalse(a === v.renderedImage(for: CGSize(width: 1000, height: 700), scale: 1))
        XCTAssertEqual(a.width, 1280)
    }

    func testArcTintsLowerLeftNotUpperRight() {
        let img = PaintedBackdropView(backdrop: dark).renderedImage(for: CGSize(width: 1280, height: 800), scale: 1)
        // Mid-band point at radius ~390 pt from the arc centre (190, 60 y-up), 45 degrees: (466, 464 from top); (1200, 80) is the far upper right.
        XCTAssertGreaterThan(saturation(img, x: 466, y: 464), saturation(img, x: 1200, y: 80) + 0.03)
    }

    func testDrawSourceStretchesCacheOnlyDuringLiveResize() {
        XCTAssertEqual(PaintedBackdropView.drawSource(inLiveResize: true, hasCache: true), .cachedStretched)
        XCTAssertEqual(PaintedBackdropView.drawSource(inLiveResize: true, hasCache: false), .render)
        XCTAssertEqual(PaintedBackdropView.drawSource(inLiveResize: false, hasCache: true), .render)
        XCTAssertEqual(PaintedBackdropView.drawSource(inLiveResize: false, hasCache: false), .render)
    }

    func testChangingBackdropDropsCache() {
        let v = PaintedBackdropView(backdrop: dark)
        let size = CGSize(width: 640, height: 400)
        let a = v.renderedImage(for: size, scale: 1)
        v.backdrop = light
        XCTAssertFalse(a === v.renderedImage(for: size, scale: 1))
    }

    func testPassesClicksThrough() {
        let v = PaintedBackdropView(backdrop: dark)
        v.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertNil(v.hitTest(NSPoint(x: 50, y: 50)))
        XCTAssertTrue(v.isOpaque)
    }

    /// Spec anti-goal: text on the left dock's glass panel (panel colour at chromeOpacity over the backdrop) stays >= 4.5:1
    /// wherever the arc sits behind the sidebar (x 40-340 of a 1280x800 window).
    func testSidebarGlassKeepsTextReadableOverBackdrop() throws {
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
            var darkest = (r: 255.0, g: 255.0, b: 255.0), lightest = (r: 0.0, g: 0.0, b: 0.0)
            var lo = 2.0, hi = -1.0
            for y in stride(from: 0, to: h, by: 2) {
                for x in 40...340 {
                    let i = (y * w + x) * 4
                    let (r, g, b) = (Double(data[i]), Double(data[i + 1]), Double(data[i + 2]))
                    let l = Contrast.luminance(NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1))
                    if l < lo { lo = l; darkest = (r, g, b) }
                    if l > hi { hi = l; lightest = (r, g, b) }
                }
            }
            let chrome = ChromeTheme(theme: theme)
            let a = CGFloat(theme.style.chromeOpacity)
            let panel = try XCTUnwrap(chrome.panel.usingColorSpace(.sRGB))
            func glass(over p: (r: Double, g: Double, b: Double)) -> NSColor {
                func mix(_ f: CGFloat, _ b: Double) -> CGFloat { f * a + CGFloat(b / 255) * (1 - a) }
                return NSColor(srgbRed: mix(panel.redComponent, p.r), green: mix(panel.greenComponent, p.g),
                               blue: mix(panel.blueComponent, p.b), alpha: 1)
            }
            for (name, over) in [("darkest", darkest), ("lightest", lightest)] {
                let surface = glass(over: over)
                for (n, col) in [("text", chrome.text), ("secondaryText", chrome.secondaryText)] {
                    let r = Contrast.ratio(col, surface)
                    print("SIDEBAR-CONTRAST \(theme.id) \(name) \(n) \(r)")
                    XCTAssertGreaterThanOrEqual(r, 4.5, "\(theme.id) \(n) over \(name) backdrop")
                }
            }
        }
    }
}
