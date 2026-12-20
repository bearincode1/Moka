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

    /// Folio II: every built-in shares one style (islands 17 / gap 9 on the matte frame, no material); only colour differs.
    func testOneFolioStyleForEveryTheme() throws {
        let by = Dictionary(uniqueKeysWithValues: BuiltInThemes.all.map { ($0.id, $0) })
        for t in BuiltInThemes.all {
            XCTAssertTrue(t.style.islands, t.id)
            XCTAssertEqual(t.style.cornerRadius, 17, t.id)
            XCTAssertEqual(t.style.gap, 9, t.id)
            XCTAssertEqual(t.style.material, "none", t.id)
            XCTAssertEqual(t.style.chromeOpacity, 1, accuracy: 0.0001, t.id)
            XCTAssertEqual(t.style.editorOpacity, 1, accuracy: 0.0001, t.id)
            XCTAssertNotNil(RoastStyle.for(t), "\(t.id) gets the Folio presentation")
            for key in ["document", "action", "actionText", "wash"] { XCTAssertNotNil(t.chrome[key], "\(t.id) \(key)") }
        }
        XCTAssertEqual(by["tundra"]!.chrome["accent"], "#A0BFDA")
        XCTAssertEqual(by["terracotta"]!.chrome["panel"], "#F6EDE4")
    }

    func testRoastPalettes() {
        for (t, dark) in [(BuiltInThemes.darkRoast, true), (BuiltInThemes.lightRoast, false)] {
            XCTAssertEqual(t.isDark, dark)
            XCTAssertEqual(t.chrome["panel"], dark ? "#211E1B" : "#F6F1E7")
            XCTAssertEqual(t.chrome["text"], dark ? "#F6EEDE" : "#2A2520")
            XCTAssertEqual(t.chrome["accent"], dark ? "#FF9272" : "#AC3821")
            XCTAssertEqual(t.style.windowBackground, dark ? "#0A0807" : "#E6DCCD")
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
