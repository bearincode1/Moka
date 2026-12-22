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

    func testSymbolSegments() {
        let c = QuietSegmentedControl(symbols: [("doc.plaintext", "Editor only"), ("rectangle.split.2x1", "Editor and Preview"), ("eye", "Preview only")])
        XCTAssertEqual(c.segmentCount, 3)
        XCTAssertEqual(c.titles, ["Editor only", "Editor and Preview", "Preview only"], "the labels name the segments")
        XCTAssertEqual(c.symbols ?? [], ["doc.plaintext", "rectangle.split.2x1", "eye"])
        XCTAssertEqual(c.intrinsicContentSize.width, 3 * 32 + 6, "icon segments are square-ish, not as wide as their labels")
        let kids = c.accessibilityChildren() as? [NSAccessibilityElement] ?? []
        XCTAssertEqual(kids.map { $0.accessibilityLabel() ?? "" }, ["Editor only", "Editor and Preview", "Preview only"])
        c.frame = NSRect(origin: .zero, size: c.intrinsicContentSize)
        XCTAssertEqual(c.toolTip(at: NSPoint(x: 50, y: 15)), "Editor and Preview")
        c.select(1, notify: false)
        for dark in [true, false] {
            RoastTestTheme.with(dark: dark, roast: true) {
                ViewSnapshot.write(c, size: c.bounds.size, dark: dark, name: "quiet-segments-icons-\(dark ? "dark" : "light")")
            }
        }
    }

    func testALongTitleTakesRoomFromTheShortOnesWhenNarrow() {
        let c = QuietSegmentedControl(titles: ["Open", "Mine", "Requested", "Closed"])
        c.frame = NSRect(x: 0, y: 0, width: 600, height: 30)
        XCTAssertEqual(c.segmentRect(0).width, c.segmentRect(2).width, accuracy: 0.5, "all alike while there is room")
        c.frame.size.width = 290
        let text = ("Requested" as NSString).size(withAttributes: [.font: UI.Font.ui(13, .medium)]).width
        XCTAssertGreaterThanOrEqual(c.segmentRect(2).width, text + 4)
        XCTAssertLessThan(c.segmentRect(0).width, c.segmentRect(2).width)
        XCTAssertEqual(c.segmentRect(3).maxX, 290 - 3, accuracy: 0.5)
        for i in 0..<4 { XCTAssertEqual(c.segment(at: NSPoint(x: c.segmentRect(i).midX, y: 15)), i) }
    }
}
