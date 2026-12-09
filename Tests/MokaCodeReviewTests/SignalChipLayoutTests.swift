import AppKit
import XCTest
@testable import MokaCodeReview

@MainActor final class SignalChipLayoutTests: XCTestCase {
    /// In a FlowRow the chip keeps the width of its text (it used to collapse to a 22-pt circle).
    func testChipKeepsItsWidthInAFlowRow() {
        let chip = SignalChip(monitor: ScorecardMonitor(kind: .security, level: .low, reasons: []))
        let row = FlowRow([chip]); row.frame = NSRect(x: 0, y: 0, width: 600, height: 40)
        for _ in 0..<2 { row.needsLayout = true; row.layoutSubtreeIfNeeded() }
        XCTAssertGreaterThan(chip.frame.width, 80)
    }
}
