import XCTest
import AppKit
@testable import IDEmApp
@testable import IDEmCore

@MainActor
final class FontSweepTests: XCTestCase {
    /// Chrome code must use `UI.Font.ui` / `UI.Font.monoUI` so the Roast themes can swap the family. A line that really
    /// needs a raw system font (editor, terminal grid, log/data bodies, syntax) says so with a trailing
    /// `// font-sweep: allow <reason>` marker; `UITheme.swift` itself defines the helpers and is exempt.
    func testNoChromeSystemFonts() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let pattern = try NSRegularExpression(pattern: #"(?<![A-Za-z])(systemFont|monospacedSystemFont|boldSystemFont)\(ofSize"#)
        var offenders: [String] = []
        let e = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let url as URL in e where url.pathExtension == "swift" && url.lastPathComponent != "UITheme.swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for (i, line) in text.components(separatedBy: "\n").enumerated() {
                if line.contains("font-sweep: allow") { continue }
                if pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    let rel = url.path.replacingOccurrences(of: sources.path + "/", with: "")
                    offenders.append("\(rel):\(i + 1): \(line.trimmingCharacters(in: .whitespaces).prefix(110))")
                }
            }
        }
        XCTAssertTrue(offenders.isEmpty, "\(offenders.count) chrome system-font call(s):\n" + offenders.joined(separator: "\n"))
    }

    func testHelpersMatchSystemFontsUnderNonRoastThemes() {
        RoastTestTheme.with(dark: false, roast: false) {
            for size in [10, 11, 12, 13, 19] as [CGFloat] {
                for w in [NSFont.Weight.regular, .medium, .semibold, .bold] {
                    XCTAssertEqual(UI.Font.ui(size, w), NSFont.systemFont(ofSize: size, weight: w))
                    XCTAssertEqual(UI.Font.monoUI(size, w), NSFont.monospacedSystemFont(ofSize: size, weight: w))
                }
            }
        }
    }

    func testHelpersUseRoastFamiliesUnderRoast() {
        RoastTestTheme.with(dark: true, roast: true) {
            XCTAssertEqual(UI.Font.ui(13, .medium).familyName, "Instrument Sans")
            XCTAssertEqual(UI.Font.monoUI(11).familyName, "IBM Plex Mono")
        }
    }
}
