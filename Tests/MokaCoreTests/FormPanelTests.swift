import AppKit
import XCTest
@testable import MokaCore

/// The shared dialog that replaces NSAlert-with-accessory: fields, results, keys and the Roast look.
@MainActor
final class FormPanelTests: XCTestCase {
    private func form() -> FormPanel {
        FormPanel(title: "Rename session", message: "The branch keeps its name.",
                  fields: [.text("Name", initial: "Fix login", placeholder: "Session name"),
                           .choice("Agent", items: ["Claude", "Codex"], selected: 1),
                           .suggest("Model", initial: "", placeholder: "Agent default", suggestions: ["opus", "sonnet"]),
                           .longText("Notes", initial: "line 1\nline 2", editable: true, mono: false, height: 90)],
                  confirm: "Rename")
    }

    func testResultReadsEveryFieldAndConfirmReturnsIt() {
        let f = form()
        XCTAssertEqual(f.result, FormResult(values: ["Fix login", "1", "", "line 1\nline 2"]))
        f.setText(0, "  Fix sign-in  ")
        f.setText(1, "Claude")
        f.setText(2, "sonnet")
        var got: FormResult??
        f.begin(for: nil) { got = $0 }
        f.confirmForTesting()
        XCTAssertEqual(got??.trimmed(0), "Fix sign-in")
        XCTAssertEqual(got??.index(1), 0)
        XCTAssertEqual(got??[2], "sonnet")
    }

    func testMessageCanChangeAndChoicesReportTheirChange() {
        let f = FormPanel(title: "Run?", message: "Claude reviews it.",
                          fields: [.choice("Agent", items: ["Claude", "Codex"])])
        f.setMessage("Codex reviews it.")
        XCTAssertEqual(f.message, "Codex reviews it.")
        let pop = try! XCTUnwrap(f.fieldViews.first as? FieldPopUpButton)
        var picked: [Int] = []
        pop.onChange = { picked.append($0) }
        pop.selectItem(at: 1)
        _ = pop.sendAction(pop.action, to: pop.target)
        XCTAssertEqual(picked, [1])
    }

    func testCancelAndValidation() {
        let f = form()
        var got: FormResult?? = .none
        f.validate = { !$0.trimmed(0).isEmpty }
        f.begin(for: nil) { got = $0 }
        f.setText(0, "   ")
        f.confirmForTesting()
        XCTAssertNil(got, "an invalid value keeps the panel open")
        f.cancelForTesting()
        XCTAssertEqual(got, .some(nil), "cancel returns nil")
    }

    func testFieldsUseTheSharedFieldLookAndFitThePanel() {
        let f = form()
        let root = f.snapshotView
        root.layoutSubtreeIfNeeded()
        XCTAssertTrue(f.fieldViews[0] is FieldTextBox)
        XCTAssertTrue(f.fieldViews[1] is FieldPopUpButton)
        XCTAssertTrue(f.fieldViews[2] is FieldSuggestBox)
        XCTAssertTrue(f.fieldViews[3] is FieldTextArea)
        for v in f.fieldViews {
            let r = v.convert(v.bounds, to: root)
            XCTAssertTrue(root.bounds.contains(r), "\(v) fits: \(r) in \(root.bounds)")
            XCTAssertEqual(r.minX, 24, accuracy: 0.5, "fields line up on the left margin")
        }
    }

    func testRoastHeadingAndKeys() {
        for dark in [false, true] {
            RoastTestTheme.with(dark: dark, roast: true) {
                let f = form()
                f.refreshRoast()
                XCTAssertEqual(f.headingFontForTesting.familyName, "Inter Variable")
                XCTAssertTrue(f.visibleButtonsForTesting.allSatisfy { $0 is RoastButton })
                XCTAssertEqual(f.visibleButtonsForTesting.filter { $0.keyEquivalent == "\r" }.count, 1)
                XCTAssertEqual(f.visibleButtonsForTesting.filter { $0.keyEquivalent == "\u{1b}" }.count, 1)
                ViewSnapshot.write(f.snapshotView, size: f.snapshotView.fittingSize, dark: dark, name: "form-panel-\(dark ? "dark" : "light")-roast")
            }
        }
        RoastTestTheme.with(dark: true, roast: false) {
            let f = form()
            f.refreshRoast()
            XCTAssertTrue(f.visibleButtonsForTesting.allSatisfy { $0 is RoastButton }, "one Folio look in every theme")
            ViewSnapshot.write(f.snapshotView, size: f.snapshotView.fittingSize, dark: true, name: "form-panel-dark")
        }
    }
}

@MainActor
final class CheckboxTickTests: XCTestCase {
    /// The tick's corner sits below both of its ends on screen, in a flipped button as in an unflipped view.
    func testTickPointsDownOnScreen() {
        let box = NSRect(x: 4, y: 4, width: 16, height: 16)
        let b = FlatToggleButton(title: "Pause between stages", target: nil, action: nil)
        XCTAssertTrue(b.isFlipped, "NSButton draws flipped")
        let f = FlatToggleButton.tickPoints(in: box, flipped: true)
        XCTAssertGreaterThan(f[1].y, f[0].y); XCTAssertGreaterThan(f[1].y, f[2].y)
        let u = FlatToggleButton.tickPoints(in: box, flipped: false)
        XCTAssertLessThan(u[1].y, u[0].y); XCTAssertLessThan(u[1].y, u[2].y)
    }
}

@MainActor
final class CheckboxShapeTests: XCTestCase {
    func testCheckboxStaysSquareUnderRoast() {
        RoastTestTheme.with(dark: false, roast: true) {
            XCTAssertLessThanOrEqual(FlatToggleButton.checkboxRadius, 4)
        }
    }
}
