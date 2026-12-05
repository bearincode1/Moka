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
        let ctx = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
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
}
