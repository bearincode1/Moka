import XCTest
import AppKit
@testable import IDEmCore

final class IconCatalogTests: XCTestCase {
    @MainActor func testEveryIconExistsInBothRoasts() {
        for t in [BuiltInThemes.darkRoast, BuiltInThemes.lightRoast] {
            for i in ToolIcon.allCases {
                let img = IconCatalog.image(i, for: t)
                XCTAssertNotNil(img, "\(t.id) \(i)")
                XCTAssertEqual(img?.size, NSSize(width: 20, height: 20), "\(t.id) \(i)")
                XCTAssertEqual(img?.isTemplate, false, "\(t.id) \(i)")
            }
        }
    }

    @MainActor func testNonRoastThemesGetNil() {
        XCTAssertNil(IconCatalog.image(.git, for: BuiltInThemes.phpstormDark))
    }

    @MainActor func testFallbackSymbol() {
        let symbol = "arrow.triangle.branch"
        let expected = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let img = IconCatalog.image(.git, fallbackSymbol: symbol, theme: BuiltInThemes.phpstormDark)
        XCTAssertNotNil(img)
        XCTAssertEqual(img?.size, expected?.size)
        XCTAssertEqual(img?.isTemplate, expected?.isTemplate)
        XCTAssertEqual(img?.isTemplate, true)

        let enamel = IconCatalog.image(.git, fallbackSymbol: symbol, theme: BuiltInThemes.darkRoast)
        XCTAssertEqual(enamel?.size, NSSize(width: 20, height: 20))
        XCTAssertEqual(enamel?.isTemplate, false)
    }

    @MainActor func testDarkAndLightSetsDiffer() {
        let d = IconCatalog.image(.tasks, for: BuiltInThemes.darkRoast)?.tiffRepresentation
        let l = IconCatalog.image(.tasks, for: BuiltInThemes.lightRoast)?.tiffRepresentation
        XCTAssertNotNil(d); XCTAssertNotNil(l)
        XCTAssertNotEqual(d, l)
    }

    func testCatalogCoversAllIconsInBothSets() {
        for i in ToolIcon.allCases {
            XCTAssertNotNil(IconCatalog.svg["dark/\(i.rawValue)"])
            XCTAssertNotNil(IconCatalog.svg["light/\(i.rawValue)"])
        }
    }
}
