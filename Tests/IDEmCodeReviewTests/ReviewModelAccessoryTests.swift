import XCTest
import AppKit
@testable import IDEmCodeReview

@MainActor
final class ReviewModelAccessoryTests: XCTestCase {
    /// The Run-review alert's accessory must fit the alert's narrow content column: label above the field, a frame
    /// no wider than the column, and the field spanning it.
    func testModelAccessoryFitsTheAlertColumn() {
        let (view, combo) = CodeReviewPanel.modelAccessory(choices: ["Agent default", "opus"], selected: "opus")
        XCTAssertLessThanOrEqual(view.frame.width, CodeReviewPanel.alertAccessoryWidth)
        XCTAssertGreaterThan(view.frame.height, combo.fittingSize.height, "label sits above the field")
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(combo.frame.width, view.frame.width, accuracy: 1)
        XCTAssertEqual(combo.stringValue, "opus")
        XCTAssertEqual(combo.placeholderString, CodeReviewPanel.agentDefaultModel)
    }
}
