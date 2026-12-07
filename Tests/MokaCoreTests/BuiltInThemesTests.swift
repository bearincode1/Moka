import XCTest
import AppKit
@testable import MokaCore

final class BuiltInThemesTests: XCTestCase {
    /// Measured exceptions to the 3:1 token floor (2:1 for comments). Built-ins stay faithful to their sources, so a
    /// palette that falls short is listed here with its measured ratio; each entry asserts that ratio (±0.05).
    static let allowlist: [String: [String: Double]] = [
        "catppuccin-latte": ["type": 2.31, "string": 2.96, "number": 2.64, "operator": 2.47, "attribute": 2.31,
                             "constant": 2.64, "annotation": 2.31, "escape": 2.34, "link": 2.81]]

    private func color(_ s: String?) -> NSColor { ThemeColor.parse(s ?? "#FF00FF")! }

    func testOrderAndNames() {
        XCTAssertEqual(BuiltInThemes.all.map(\.id), ["phpstorm-dark", "phpstorm-light", "islands-dark", "islands-light",
            "catppuccin-mocha", "catppuccin-latte", "dracula", "monokai-classic", "cyberpunk-neon",
            "light-roast", "dark-roast"])
        XCTAssertEqual(BuiltInThemes.all.map(\.name), ["Moka Dark", "Moka Light", "Moka Islands Dark", "Moka Islands Light",
            "Catppuccin Mocha", "Catppuccin Latte", "Dracula", "Monokai (classic)", "Cyberpunk Neon",
            "Light Roast", "Dark Roast"])
        XCTAssertEqual(Set(BuiltInThemes.all.map(\.id)).count, 11)
    }

    func testStylesAndSources() throws {
        let by = Dictionary(uniqueKeysWithValues: BuiltInThemes.all.map { ($0.id, $0) })
        for id in ["islands-dark", "islands-light"] {
            XCTAssertTrue(by[id]!.style.islands)
        }
        XCTAssertFalse(by["phpstorm-dark"]!.style.islands)
        XCTAssertEqual(by["islands-dark"]!.tokens, by["phpstorm-dark"]!.tokens)
        XCTAssertEqual(by["islands-light"]!.chrome, by["phpstorm-light"]!.chrome)
        let c = by["cyberpunk-neon"]!
        XCTAssertTrue(c.style.islands)
        XCTAssertEqual(c.style.material, "underWindow")
        XCTAssertEqual(c.style.chromeOpacity, 0.92, accuracy: 0.0001)
        XCTAssertEqual(c.style.windowBackground, "#07051A")
        XCTAssertEqual(by["catppuccin-mocha"]!.source, "Catppuccin (MIT) — github.com/catppuccin")
        XCTAssertEqual(by["catppuccin-latte"]!.source, "Catppuccin (MIT) — github.com/catppuccin")
        XCTAssertEqual(by["dracula"]!.source, "Dracula (MIT) — draculatheme.com")
        XCTAssertTrue(try XCTUnwrap(by["monokai-classic"]!.source).contains("not Monokai Pro"))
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
        XCTAssertTrue(light.contains { $0.id == "catppuccin-latte" })
        XCTAssertTrue(light.allSatisfy { !$0.isDark })
        XCTAssertEqual(BuiltInThemes.all.filter { !$0.isDark }.map(\.id), ["phpstorm-light", "islands-light", "catppuccin-latte", "light-roast"])
        XCTAssertEqual(BuiltInThemes.all.filter(\.isDark).count, 7)
    }
}
