import XCTest
import AppKit
@testable import MokaCore

@MainActor final class QuietSegmentedControlTests: XCTestCase {
    private final class Sink: NSObject { var hits = 0; @objc func hit(_ s: Any?) { hits += 1 } }

    func testSelectionAndCallbacks() {
        let c = QuietSegmentedControl(titles: ["Active", "Running", "Done", "All"])
        XCTAssertEqual(c.segmentCount, 4)
        XCTAssertEqual(c.selectedSegment, 0)
        var seen: [Int] = []
        c.onSelect = { seen.append($0) }
        c.select(2, notify: false)
        XCTAssertEqual(c.selectedSegment, 2)
        XCTAssertEqual(seen, [], "silent select does not notify")
        c.select(3)
        XCTAssertEqual(c.selectedSegment, 3)
        XCTAssertEqual(seen, [3])
        c.select(9)
        XCTAssertEqual(c.selectedSegment, 3, "out of range is ignored")
    }

    func testTargetActionFires() {
        let c = QuietSegmentedControl(titles: ["A", "B"])
        let sink = Sink()
        c.target = sink
        c.action = #selector(Sink.hit(_:))
        c.select(1)
        XCTAssertEqual(sink.hits, 1)
        c.select(1, notify: false)
        XCTAssertEqual(sink.hits, 1)
    }

    func testClickAndKeyboardSelect() {
        let c = QuietSegmentedControl(titles: ["A", "B", "C", "D"])
        c.frame = NSRect(x: 0, y: 0, width: 400, height: 30)
        XCTAssertEqual(c.segment(at: NSPoint(x: 5, y: 15)), 0)
        XCTAssertEqual(c.segment(at: NSPoint(x: 395, y: 15)), 3)
        XCTAssertNil(c.segment(at: NSPoint(x: -4, y: 15)))
        c.select(1)
        c.moveSelection(by: 1)
        XCTAssertEqual(c.selectedSegment, 2)
        c.moveSelection(by: 5)
        XCTAssertEqual(c.selectedSegment, 3, "clamped")
        c.moveSelection(by: -9)
        XCTAssertEqual(c.selectedSegment, 0)
        XCTAssertTrue(c.acceptsFirstResponder)
    }

    func testSizes() {
        let c = QuietSegmentedControl(titles: ["Active", "Running", "Done", "All"])
        XCTAssertEqual(c.intrinsicContentSize.height, 30)
        XCTAssertGreaterThan(c.intrinsicContentSize.width, 120)
        XCTAssertEqual(QuietSegmentedControl.trackRadius, 10)
    }

    func testAccessibilityIsARadioGroup() {
        let c = QuietSegmentedControl(titles: ["Active", "Running", "Done", "All"])
        XCTAssertEqual(c.accessibilityRole(), .radioGroup)
        let kids = c.accessibilityChildren() as? [NSAccessibilityElement] ?? []
        XCTAssertEqual(kids.count, 4)
        XCTAssertEqual(kids.map { $0.accessibilityLabel() ?? "" }, ["Active", "Running", "Done", "All"])
        XCTAssertTrue(kids.allSatisfy { $0.accessibilityRole() == .radioButton })
        c.select(2, notify: false)
        let kids2 = c.accessibilityChildren() as? [NSAccessibilityElement] ?? []
        XCTAssertEqual(kids2.map { ($0.accessibilityValue() as? NSNumber)?.intValue ?? -1 }, [0, 0, 1, 0])
    }

    func testAccessibilityPressOnChildSelectsAndNotifies() throws {
        let c = QuietSegmentedControl(titles: ["Active", "Running", "Done", "All"])
        var seen: [Int] = []
        c.onSelect = { seen.append($0) }
        let kids = try XCTUnwrap(c.accessibilityChildren() as? [NSAccessibilityElement])
        XCTAssertTrue(kids[2].accessibilityPerformPress())
        XCTAssertEqual(c.selectedSegment, 2)
        XCTAssertEqual(seen, [2])
    }

    func testFocusRingMaskCoversTheTrackAndWidthIsCompressible() {
        let c = QuietSegmentedControl(titles: ["Active", "Running", "Done", "All"])
        c.frame = NSRect(x: 0, y: 0, width: 200, height: 30)
        XCTAssertEqual(c.focusRingMaskBounds, c.bounds)
        XCTAssertLessThan(c.contentCompressionResistancePriority(for: .horizontal).rawValue, 500)
    }
}
