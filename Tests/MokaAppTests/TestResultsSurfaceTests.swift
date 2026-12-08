import XCTest
import AppKit
import MokaCore
@testable import MokaApp

/// The Tests tool window sits on the theme surface like the Find results: no system backgrounds or dividers.
@MainActor
final class TestResultsSurfaceTests: XCTestCase {
    private func all<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
        ((v as? T).map { [$0] } ?? []) + v.subviews.flatMap { all(type, in: $0) }
    }

    func testPanesDrawNoSystemBackground() {
        RoastTestTheme.with(dark: true, roast: true) {
            let p: NSView = TestResultsPanel(frame: NSRect(x: 0, y: 0, width: 900, height: 260))
            XCTAssertTrue(p is ThemedView)
            XCTAssertTrue(all(NSScrollView.self, in: p).allSatisfy { !$0.drawsBackground })
            XCTAssertTrue(all(NSTextView.self, in: p).allSatisfy { !$0.drawsBackground })
            XCTAssertTrue(all(NSSplitView.self, in: p).allSatisfy { $0 is ThemedSplitView })
            XCTAssertTrue(all(NSBox.self, in: p).isEmpty, "the top rule is the themed border, not a system separator")
        }
    }
}
