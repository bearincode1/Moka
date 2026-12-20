import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// The pop-ups of Settings › Editor › Typography list real fonts instead of asking for a PostScript name.
final class FontChoicesTests: XCTestCase {
    func testInterfaceFontsStartWithInstrumentSansAndTheSystemFont() {
        let options = FontChoices.interface(current: "Inter Variable", families: ["Zapfino", "Instrument Sans", "Inter Variable", "Avenir", ".Hidden"])
        XCTAssertEqual(options.map(\.value), ["Instrument Sans", "System", "Avenir", "Inter Variable", "Zapfino"])
        XCTAssertEqual(options.first?.title, "Instrument Sans (default)")
    }

    func testAnInterfaceFontThatIsNotInstalledStaysSelectable() {
        let options = FontChoices.interface(current: "Suisse Intl", families: ["Avenir"])
        XCTAssertEqual(options.last?.value, "Suisse Intl")
        XCTAssertEqual(options.last?.title, "Suisse Intl (not installed)")
    }

    func testEditorFontsAreMonospacedFacesByPostScriptName() {
        RoastTestTheme.registerRepoFonts()
        let options = FontChoices.editor(current: "JetBrainsMono-Regular", families: ["Helvetica", "Menlo", "JetBrains Mono"])
        XCTAssertTrue(options.contains { $0.value == "JetBrainsMono-Regular" && $0.title == "JetBrains Mono" }, "the bundled default")
        XCTAssertTrue(options.contains { $0.value == "Menlo-Regular" && $0.title == "Menlo" })
        XCTAssertFalse(options.contains { $0.title == "Helvetica" }, "proportional fonts are left out")
        XCTAssertEqual(Set(options.map(\.value)).count, options.count, "each face once")
        XCTAssertFalse(FontChoices.editor(current: "Menlo-Regular").isEmpty, "the installed fonts by default")
    }

    func testAnEditorFontOutsideTheListStaysFirst() {
        let options = FontChoices.editor(current: "NoSuchFont-Regular")
        XCTAssertEqual(options.first?.value, "NoSuchFont-Regular")
        XCTAssertEqual(options.first?.title, "NoSuchFont-Regular (not installed)")
    }
}
