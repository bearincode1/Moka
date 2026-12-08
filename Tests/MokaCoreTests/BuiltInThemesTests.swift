import XCTest
import AppKit
@testable import MokaCore

final class BuiltInThemesTests: XCTestCase {
    /// Measured exceptions to the 3:1 token floor (2:1 for comments). Built-ins stay faithful to their sources, so a
    /// palette that falls short is listed here with its measured ratio; each entry asserts that ratio (±0.05).
    static let allowlist: [String: [String: Double]] = [:]

    private func color(_ s: String?) -> NSColor { ThemeColor.parse(s ?? "#FF00FF")! }

    func testOrderAndNames() {
        XCTAssertEqual(BuiltInThemes.all.map(\.id), ["dark-roast", "light-roast", "tundra", "terracotta", "moka-glass-dark", "moka-glass-light"])
        XCTAssertEqual(BuiltInThemes.all.map(\.name), ["Dark Roast", "Light Roast", "Tundra", "Terracotta", "Moka Glass Dark", "Moka Glass Light"])
        XCTAssertEqual(BuiltInThemes.defaultID(dark: true), "moka-glass-dark")
        XCTAssertEqual(BuiltInThemes.defaultID(dark: false), "moka-glass-light")
    }

    func testStylesAndSources() throws {
        let by = Dictionary(uniqueKeysWithValues: BuiltInThemes.all.map { ($0.id, $0) })
        XCTAssertTrue(BuiltInThemes.all.allSatisfy { $0.style.islands }, "every built-in is an islands theme")
        for id in ["moka-glass-dark", "moka-glass-light"] {
            let g = by[id]!
            XCTAssertEqual(g.style.material, "underWindow")
            XCTAssertEqual(g.style.chromeOpacity, 0.72, accuracy: 0.0001)
            XCTAssertEqual(g.style.cornerRadius, 12)
        }
        XCTAssertEqual(by["tundra"]!.chrome["accent"], "#8FB8D8")
        XCTAssertEqual(by["terracotta"]!.chrome["panel"], "#F9EFE6")
        // Only the two Roast themes get the Roast look (painted backdrop, Fraunces, enamel icons).
        XCTAssertEqual(BuiltInThemes.all.filter { RoastStyle.for($0) != nil }.map(\.id), ["dark-roast", "light-roast"])
    }

    func testRoastStyles() {
        for (t, dark) in [(BuiltInThemes.darkRoast, true), (BuiltInThemes.lightRoast, false)] {
            XCTAssertEqual(t.isDark, dark)
            XCTAssertTrue(t.style.islands)
            XCTAssertEqual(t.style.cornerRadius, 22)
            XCTAssertEqual(t.style.gap, 8)
            XCTAssertEqual(t.style.material, "none")
            XCTAssertEqual(t.style.chromeOpacity, dark ? 0.55 : 0.58, accuracy: 0.0001)
            XCTAssertEqual(t.style.editorOpacity, dark ? 0.82 : 0.86, accuracy: 0.0001)
            XCTAssertEqual(t.chrome["panel"], dark ? "#2B2621" : "#FDFBF7")
            XCTAssertEqual(t.chrome["text"], dark ? "#EDE5D8" : "#2A231D")
            XCTAssertEqual(t.style.windowBackground, dark ? "#171411" : "#ECE2D4")
        }
    }

    func testAllBuiltInsComplete() {
        for b in BuiltInThemes.all {
            let d = ThemeDerivation.complete(b)
            for k in ThemeDerivation.chromeKeys { XCTAssertNotNil(d.chrome[k].flatMap(ThemeColor.parse), "\(b.id) chrome \(k)") }
            for k in ThemeDerivation.editorKeys { XCTAssertNotNil(d.editor[k].flatMap(ThemeColor.parse), "\(b.id) editor \(k)") }
            for k in ThemeDerivation.tokenKeys { XCTAssertNotNil(d.tokens[k].flatMap(ThemeColor.parse), "\(b.id) token \(k)") }
            XCTAssertNotNil(d.style.windowBackground)
        }
    }

    func testTokenContrast() {
        for b in BuiltInThemes.all {
            let bg = color(b.editor["background"])
            for k in ThemeDerivation.tokenKeys {
                let r = Contrast.ratio(color(b.tokens[k]), bg)
                if let expected = Self.allowlist[b.id]?[k] {
                    XCTAssertEqual(r, expected, accuracy: 0.05, "\(b.id) \(k) allowlisted ratio changed")
                } else {
                    XCTAssertGreaterThanOrEqual(r, k == "comment" ? 2.0 : 3.0, "\(b.id) \(k) \(b.tokens[k] ?? "")")
                }
            }
        }
    }

    func testIslandsBackdropFloor() {
        for b in BuiltInThemes.all {
            let d = ThemeDerivation.complete(b)
            let w = color(d.style.windowBackground)
            XCTAssertGreaterThanOrEqual(Contrast.ratio(w, color(d.chrome["panel"])), 1.20, b.id)
            XCTAssertGreaterThanOrEqual(Contrast.ratio(w, color(d.chrome["editor"])), 1.20, b.id)
        }
    }

    func testPickerFiltersByAppearance() {
        let light = ThemeRegistry.shared.all.filter { !$0.isDark }
        XCTAssertTrue(light.contains { $0.id == "terracotta" })
        XCTAssertTrue(light.allSatisfy { !$0.isDark })
        XCTAssertEqual(BuiltInThemes.all.filter { !$0.isDark }.map(\.id), ["light-roast", "terracotta", "moka-glass-light"])
        XCTAssertEqual(BuiltInThemes.all.filter(\.isDark).count, 3)
    }
}
