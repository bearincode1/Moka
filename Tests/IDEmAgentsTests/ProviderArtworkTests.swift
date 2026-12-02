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
}
