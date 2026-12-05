import AppKit
import XCTest
@testable import IDEmAgents

@MainActor
final class ProviderArtworkTests: XCTestCase {
    func testBuiltInsRenderDistinctTemplateArtwork() throws {
        var drawings = Set<Data>()
        for id in ["claude", "copilot", "codex"] {
            let image = try XCTUnwrap(ProviderArtwork.image(profileID: id, symbol: "star"))
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 20, height: 20))
            drawings.insert(try XCTUnwrap(image.tiffRepresentation))
        }
        XCTAssertEqual(drawings.count, 3)
    }

    func testCustomProfilesKeepConfiguredSymbolAndMissingSymbolFallback() throws {
        for (symbol, expected) in [("star", "star"), ("not-a-real-symbol", "sparkles")] {
            let image = try XCTUnwrap(ProviderArtwork.image(profileID: "custom-codex", symbol: symbol))
            XCTAssertEqual(image.tiffRepresentation, SessionFormat.symbol(expected)?.tiffRepresentation)
        }
    }

    func testXalUsesItsOwnIconInsteadOfASymbol() throws {
        XCTAssertNil(ProviderArtwork.brand(profileID: "claude"), "only Xal ships a full-colour mark")
        let brand = try XCTUnwrap(ProviderArtwork.brand(profileID: "xal"))
        XCTAssertFalse(brand.isTemplate)

        // It renders: the near-black tile, the off-white X and the gold cursor bar of https://xal.sh/icon-dark.svg.
        let side = 64
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                                  hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        brand.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        var gold = 0, offWhite = 0, tile = 0
        for y in 0..<side {
            for x in 0..<side {
                let c = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                let (r, g, b) = (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
                if r > 200, g > 140, g < 215, b < 110 { gold += 1 }
                else if r > 200, g > 200, b > 190 { offWhite += 1 }
                else if r < 40, g < 40, b < 45, c.alphaComponent > 0.9 { tile += 1 }
            }
        }
        XCTAssertGreaterThan(gold, 100, "the gold cursor bar")
        XCTAssertGreaterThan(offWhite, 80, "the off-white X")
        XCTAssertGreaterThan(tile, 1000, "the near-black tile")
    }

    func testBuiltInXalProfileNoLongerFallsBackToTheTerminalSymbol() throws {
        let xal = try XCTUnwrap(AgentProfile.builtIns.first { $0.id == "xal" })
        XCTAssertNotEqual(xal.icon, "terminal")
        // The row badge draws the brand mark, not the profile's symbol.
        let badge = ProviderBadge(size: 44)
        badge.profileID = "xal"; badge.symbol = xal.icon
        let rep = try XCTUnwrap(badge.bitmapImageRepForCachingDisplay(in: badge.bounds))
        badge.cacheDisplay(in: badge.bounds, to: rep)
        var gold = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                let c = try XCTUnwrap(rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                if c.redComponent > 0.8, c.greenComponent > 0.55, c.greenComponent < 0.85, c.blueComponent < 0.45 { gold += 1 }
            }
        }
        XCTAssertGreaterThan(gold, 20, "the badge shows Xal's gold bar")
    }
}
